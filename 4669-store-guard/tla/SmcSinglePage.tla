---------------------------- MODULE SmcSinglePage ----------------------------
(***************************************************************************)
(* One guest code page P holding one instruction word, one writer vCPU     *)
(* that stores the new word and then publishes, and reader vCPUs that      *)
(* sample the published flag, look up or translate the TB for P and run   *)
(* it.  QEMU keeps one TB per PC, so the TB is a single variable.          *)
(*                                                                         *)
(* Switches (one per patch or hypothesis):                                 *)
(*   GUARD         patch 5: notdirty_write() keeps the page locked until   *)
(*                 the store has landed (STORE_GUARD).                     *)
(*   PROTECT_EARLY patch 6: tlb_protect_code() in tb_lock_page0(), before  *)
(*                 the translator reads code, instead of at TB link.       *)
(*   SPLIT_FAST    the fast path's TLB compare and its host store are two  *)
(*                 steps (generated code: cmp, branch, mov).  H4.          *)
(*   STALE_NOTDIRTY the writer's TLB entry may carry TLB_NOTDIRTY while    *)
(*                 the page is not write-protected for code (another vCPU  *)
(*                 invalidated it, or migration dirty logging).  H7.       *)
(*   CHECK_UNDER_LOCK  candidate fix for H7: notdirty_write() takes the    *)
(*                 page lock before it tests DIRTY_MEMORY_CODE.            *)
(*                                                                         *)
(* Source: accel/tcg/cputlb.c notdirty_write(), mmu_lookup(), do_st_4();  *)
(* accel/tcg/tb-maint.c tb_invalidate_phys_range_fast(),                  *)
(* tb_lock_page0(), tb_page_add(); series v1 of 2026-12-17.               *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS Readers, GUARD, PROTECT_EARLY, SPLIT_FAST, STALE_NOTDIRTY,
          CHECK_UNDER_LOCK, MaxIter

W == "w"
Procs == Readers \cup {W}

VARIABLES
    mem,        \* "Old" or "New": the instruction word in guest RAM
    tb,         \* "None", "Old" or "New": what the TB for this PC executes
    prot,       \* DIRTY_MEMORY_CODE clean: page write-protected for code
    wflag,      \* TLB_NOTDIRTY set in the writer's TLB entry for P
    lock,       \* page lock holder, or "none"
    published,  \* the writer has stored, synchronised and published
    pc,
    obs,        \* reader: published, sampled before the lookup
    val,        \* reader: code word read by its translator
    res,        \* reader: content of the TB it ran
    iter,       \* reader: loop iterations
    stale       \* some reader saw published and still ran the old word

vars == <<mem, tb, prot, wflag, lock, published, pc, obs, val, res, iter,
          stale>>

Init ==
    /\ mem = "Old"
    /\ tb \in {"None", "Old"}
    /\ prot \in BOOLEAN
    /\ (tb # "None") => prot
    /\ wflag \in BOOLEAN
    /\ IF STALE_NOTDIRTY THEN prot => wflag ELSE wflag = prot
    /\ lock = "none"
    /\ published = FALSE
    /\ pc = [p \in Procs |-> IF p = W THEN "w_check" ELSE "r_obs"]
    /\ obs = [r \in Readers |-> FALSE]
    /\ val = [r \in Readers |-> "None"]
    /\ res = [r \in Readers |-> "None"]
    /\ iter = [r \in Readers |-> 0]
    /\ stale = FALSE

Goto(p, l) == pc' = [pc EXCEPT ![p] = l]

(* ---------------------------- writer --------------------------------- *)

\* Generated code compares the TLB entry: TLB_NOTDIRTY sends the store to
\* the helper, otherwise it stores directly to host memory.
WCheck ==
    /\ pc[W] = "w_check"
    /\ \/ /\ wflag
          /\ Goto(W, IF CHECK_UNDER_LOCK THEN "w_lock_first" ELSE "w_test")
          /\ UNCHANGED mem
       \/ /\ ~wflag /\ SPLIT_FAST
          /\ Goto(W, "w_fast_store")
          /\ UNCHANGED mem
       \/ /\ ~wflag /\ ~SPLIT_FAST
          /\ mem' = "New"
          /\ Goto(W, "w_publish")
    /\ UNCHANGED <<tb, prot, wflag, lock, published, obs, val, res, iter,
                   stale>>

WFastStore ==
    /\ pc[W] = "w_fast_store"
    /\ mem' = "New"
    /\ Goto(W, "w_publish")
    /\ UNCHANGED <<tb, prot, wflag, lock, published, obs, val, res, iter,
                   stale>>

\* notdirty_write(): if DIRTY_MEMORY_CODE is clean, lock the page and
\* invalidate (tb_invalidate_phys_range_fast).  The test is not made under
\* the page lock.
WTest ==
    /\ pc[W] = "w_test"
    /\ Goto(W, IF prot THEN "w_lock" ELSE "w_setdirty")
    /\ UNCHANGED <<mem, tb, prot, wflag, lock, published, obs, val, res,
                   iter, stale>>

WLock ==
    /\ pc[W] = "w_lock"
    /\ lock = "none"
    /\ lock' = W
    /\ Goto(W, "w_inval")
    /\ UNCHANGED <<mem, tb, prot, wflag, published, obs, val, res, iter,
                   stale>>

\* Candidate fix for H7: lock first, then test the code bit.
WLockFirst ==
    /\ pc[W] = "w_lock_first"
    /\ lock = "none"
    /\ lock' = W
    /\ Goto(W, IF prot THEN "w_inval" ELSE "w_unlock_or_keep")
    /\ UNCHANGED <<mem, tb, prot, wflag, published, obs, val, res, iter,
                   stale>>

\* The store overlaps the only TB of P, so P has no TB left afterwards and
\* tb_invalidate_phys_page_range__locked() unprotects it.
WInval ==
    /\ pc[W] = "w_inval"
    /\ tb' = "None"
    /\ prot' = FALSE
    /\ Goto(W, "w_unlock_or_keep")
    /\ UNCHANGED <<mem, wflag, lock, published, obs, val, res, iter, stale>>

\* Without the guard page_collection_unlock() runs here, before the store.
WUnlockOrKeep ==
    /\ pc[W] = "w_unlock_or_keep"
    /\ lock' = IF GUARD THEN lock ELSE "none"
    /\ Goto(W, "w_setdirty")
    /\ UNCHANGED <<mem, tb, prot, wflag, published, obs, val, res, iter,
                   stale>>

\* cpu_physical_memory_set_dirty_range(); tlb_set_dirty() only if the code
\* bit is dirty as well.
WSetDirty ==
    /\ pc[W] = "w_setdirty"
    /\ wflag' = IF prot THEN wflag ELSE FALSE
    /\ Goto(W, "w_store")
    /\ UNCHANGED <<mem, tb, prot, lock, published, obs, val, res, iter,
                   stale>>

\* do_st_4(): the host store; the guard ends after it.
WStore ==
    /\ pc[W] = "w_store"
    /\ mem' = "New"
    /\ lock' = IF lock = W THEN "none" ELSE lock
    /\ Goto(W, "w_publish")
    /\ UNCHANGED <<tb, prot, wflag, published, obs, val, res, iter, stale>>

\* The architected synchronisation, then a store-release of the flag.
WPublish ==
    /\ pc[W] = "w_publish"
    /\ published' = TRUE
    /\ Goto(W, "w_done")
    /\ UNCHANGED <<mem, tb, prot, wflag, lock, obs, val, res, iter, stale>>

(* ---------------------------- readers -------------------------------- *)

RObs(r) ==
    /\ pc[r] = "r_obs"
    /\ iter[r] < MaxIter
    /\ obs' = [obs EXCEPT ![r] = published]
    /\ iter' = [iter EXCEPT ![r] = @ + 1]
    /\ Goto(r, "r_lookup")
    /\ UNCHANGED <<mem, tb, prot, wflag, lock, published, val, res, stale>>

RGiveUp(r) ==
    /\ pc[r] = "r_obs"
    /\ iter[r] >= MaxIter
    /\ Goto(r, "r_done")
    /\ UNCHANGED <<mem, tb, prot, wflag, lock, published, obs, val, res,
                   iter, stale>>

RLookup(r) ==
    /\ pc[r] = "r_lookup"
    /\ IF tb # "None"
         THEN /\ res' = [res EXCEPT ![r] = tb]
              /\ Goto(r, "r_check")
         ELSE /\ Goto(r, "t_lock")
              /\ UNCHANGED res
    /\ UNCHANGED <<mem, tb, prot, wflag, lock, published, obs, val, iter,
                   stale>>

\* tb_lock_page0(); with patch 6 also tlb_protect_code() if P has no TB.
\* tlb_protect_code() sets TLB_NOTDIRTY in every vCPU's TLB.
TLock(r) ==
    /\ pc[r] = "t_lock"
    /\ lock = "none"
    /\ lock' = r
    /\ IF PROTECT_EARLY /\ tb = "None"
         THEN /\ prot' = TRUE
              /\ wflag' = TRUE
         ELSE UNCHANGED <<prot, wflag>>
    /\ Goto(r, "t_read")
    /\ UNCHANGED <<mem, tb, published, obs, val, res, iter, stale>>

TRead(r) ==
    /\ pc[r] = "t_read"
    /\ val' = [val EXCEPT ![r] = mem]
    /\ Goto(r, "t_link")
    /\ UNCHANGED <<mem, tb, prot, wflag, lock, published, obs, res, iter,
                   stale>>

\* tb_link_page(): an existing TB for the PC wins.  Before patch 6 the
\* first TB of a page protects it here (tb_page_add()).
TLink(r) ==
    /\ pc[r] = "t_link"
    /\ IF tb = "None"
         THEN /\ tb' = val[r]
              /\ res' = [res EXCEPT ![r] = val[r]]
              /\ IF PROTECT_EARLY
                   THEN UNCHANGED <<prot, wflag>>
                   ELSE /\ prot' = TRUE
                        /\ wflag' = TRUE
         ELSE /\ res' = [res EXCEPT ![r] = tb]
              /\ UNCHANGED <<tb, prot, wflag>>
    /\ lock' = "none"
    /\ Goto(r, "r_check")
    /\ UNCHANGED <<mem, published, obs, val, iter, stale>>

RCheck(r) ==
    /\ pc[r] = "r_check"
    /\ stale' = (stale \/ (obs[r] /\ res[r] = "Old"))
    /\ Goto(r, IF obs[r] THEN "r_done" ELSE "r_obs")
    /\ UNCHANGED <<mem, tb, prot, wflag, lock, published, obs, val, res,
                   iter>>

Done ==
    /\ \A p \in Procs : pc[p] \in {"w_done", "r_done"}
    /\ UNCHANGED vars

Next ==
    \/ WCheck \/ WFastStore \/ WTest \/ WLock \/ WLockFirst \/ WInval
    \/ WUnlockOrKeep \/ WSetDirty \/ WStore \/ WPublish
    \/ \E r \in Readers :
          RObs(r) \/ RGiveUp(r) \/ RLookup(r) \/ TLock(r) \/ TRead(r)
          \/ TLink(r) \/ RCheck(r)
    \/ Done

Spec == Init /\ [][Next]_vars

(* ---------------------------- properties ----------------------------- *)

TypeOK ==
    /\ mem \in {"Old", "New"}
    /\ tb \in {"None", "Old", "New"}
    /\ prot \in BOOLEAN /\ wflag \in BOOLEAN
    /\ lock \in Procs \cup {"none"}
    /\ published \in BOOLEAN /\ stale \in BOOLEAN

\* Once the writer has published, no TB of P may run the old word.
NoStaleTB == published => tb # "Old"

\* No reader that saw the publication ran the old word.
NoStaleExec == ~stale

\* A TB of P exists only while P is write-protected for code.
ProtectedWhileTB == tb # "None" => prot
=============================================================================
