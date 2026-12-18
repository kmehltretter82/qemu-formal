---------------------------- MODULE SmcCrossPage -----------------------------
(***************************************************************************)
(* H2: a store that crosses from code page P0 into code page P1, where P1  *)
(* has the lower physical index.  With STORE_GUARD the writer keeps P0     *)
(* locked after invalidating it; adding P1 to the held page_collection is *)
(* out of order, so page_trylock_add() only tries.  If P1 is busy,         *)
(* page_collection_reset_and_relock() unlocks every page in the set,       *)
(* P0 included, and relocks them in order.  A reader can retranslate P0's *)
(* old code in that gap; nothing invalidates it before the store lands.   *)
(*                                                                         *)
(* Processes: writer W; reader R0 runs the code in P0; translator X       *)
(* translates other code in P1 and so holds P1's lock now and then.       *)
(*                                                                         *)
(* Switches: GUARD (patch 5), PROTECT_EARLY (patch 6), REVALIDATE          *)
(* (candidate fix: after a relock, invalidate the held pages again).      *)
(*                                                                         *)
(* Source: accel/tcg/cputlb.c mmu_lookup(), mmu_watch_or_dirty();          *)
(* accel/tcg/tb-maint.c page_collection_lock(), page_trylock_add(),       *)
(* page_collection_reset_and_relock(); series v1 of 2026-12-17.           *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS GUARD, PROTECT_EARLY, REVALIDATE, MaxIter, XIter

W == "w"
R0 == "r0"
X == "x"
Pages == {"P0", "P1"}

VARIABLES
    mem,        \* [Pages -> {"Old","New"}]
    tb,         \* [Pages -> {"None","Old","New"}]: TB of the code the store hits
    prot,       \* [Pages -> BOOLEAN]: write-protected for code
    lock,       \* [Pages -> holder or "none"]
    published,
    pc,
    obs, val, res, iter,   \* reader R0
    xiter,      \* translator X
    stale

vars == <<mem, tb, prot, lock, published, pc, obs, val, res, iter, xiter,
          stale>>

Init ==
    /\ mem = [p \in Pages |-> "Old"]
    /\ tb = [p \in Pages |-> "Old"]
    /\ prot = [p \in Pages |-> TRUE]
    /\ lock = [p \in Pages |-> "none"]
    /\ published = FALSE
    /\ pc = [p \in {W, R0, X} |->
               CASE p = W -> "w_lock0" [] p = R0 -> "r_obs" [] p = X -> "x_lock"]
    /\ obs = FALSE /\ val = "None" /\ res = "None" /\ iter = 0
    /\ xiter = 0
    /\ stale = FALSE

Goto(p, l) == pc' = [pc EXCEPT ![p] = l]
Free(p) == lock[p] = "none"
Take(p, who) == lock' = [lock EXCEPT ![p] = who]
Drop(p) == lock' = [lock EXCEPT ![p] = "none"]

(* ---------------------------- writer --------------------------------- *)
(* mmu_watch_or_dirty() on page[0] = P0, then on page[1] = P1; both pages *)
(* are protected, so notdirty_write() invalidates each.                   *)

\* First page of the collection: locked in order, blocking.
WLock0 ==
    /\ pc[W] = "w_lock0"
    /\ Free("P0")
    /\ Take("P0", W)
    /\ Goto(W, "w_inval0")
    /\ UNCHANGED <<mem, tb, prot, published, obs, val, res, iter, xiter, stale>>

WInval0 ==
    /\ pc[W] = "w_inval0"
    /\ tb' = [tb EXCEPT !["P0"] = "None"]
    /\ prot' = [prot EXCEPT !["P0"] = FALSE]
    /\ IF GUARD THEN UNCHANGED lock ELSE Drop("P0")
    /\ Goto(W, "w_lock1")
    /\ UNCHANGED <<mem, published, obs, val, res, iter, xiter, stale>>

\* P1 has the lower index.  With P0 held, page_trylock_add() only tries.
WLock1 ==
    /\ pc[W] = "w_lock1"
    /\ IF GUARD /\ lock["P0"] = W
         THEN IF Free("P1")
                THEN /\ Take("P1", W)
                     /\ Goto(W, "w_inval1")
                ELSE /\ Drop("P0")                    \* reset: unlock all
                     /\ Goto(W, "w_relock1")
         ELSE /\ Free("P1")                           \* fresh set: blocking
              /\ Take("P1", W)
              /\ Goto(W, "w_inval1")
    /\ UNCHANGED <<mem, tb, prot, published, obs, val, res, iter, xiter, stale>>

\* page_collection_reset_and_relock(): relock in index order, P1 then P0.
WRelock1 ==
    /\ pc[W] = "w_relock1"
    /\ Free("P1")
    /\ Take("P1", W)
    /\ Goto(W, "w_relock0")
    /\ UNCHANGED <<mem, tb, prot, published, obs, val, res, iter, xiter, stale>>

WRelock0 ==
    /\ pc[W] = "w_relock0"
    /\ Free("P0")
    /\ Take("P0", W)
    /\ Goto(W, IF REVALIDATE THEN "w_reinval0" ELSE "w_inval1")
    /\ UNCHANGED <<mem, tb, prot, published, obs, val, res, iter, xiter, stale>>

\* Candidate fix: the held page may have new TBs; invalidate it again.
WReinval0 ==
    /\ pc[W] = "w_reinval0"
    /\ tb' = [tb EXCEPT !["P0"] = "None"]
    /\ prot' = [prot EXCEPT !["P0"] = FALSE]
    /\ Goto(W, "w_inval1")
    /\ UNCHANGED <<mem, lock, published, obs, val, res, iter, xiter, stale>>

WInval1 ==
    /\ pc[W] = "w_inval1"
    /\ tb' = [tb EXCEPT !["P1"] = "None"]
    /\ prot' = [prot EXCEPT !["P1"] = FALSE]
    /\ IF GUARD THEN UNCHANGED lock ELSE Drop("P1")
    /\ Goto(W, "w_store")
    /\ UNCHANGED <<mem, published, obs, val, res, iter, xiter, stale>>

\* do_st_*(): both halves land; the guard then releases every held page.
WStore ==
    /\ pc[W] = "w_store"
    /\ mem' = [p \in Pages |-> "New"]
    /\ lock' = [p \in Pages |-> IF lock[p] = W THEN "none" ELSE lock[p]]
    /\ Goto(W, "w_publish")
    /\ UNCHANGED <<tb, prot, published, obs, val, res, iter, xiter, stale>>

WPublish ==
    /\ pc[W] = "w_publish"
    /\ published' = TRUE
    /\ Goto(W, "w_done")
    /\ UNCHANGED <<mem, tb, prot, lock, obs, val, res, iter, xiter, stale>>

(* ---------------------------- reader R0 (code in P0) ----------------- *)

RObs ==
    /\ pc[R0] = "r_obs"
    /\ iter < MaxIter
    /\ obs' = published
    /\ iter' = iter + 1
    /\ Goto(R0, "r_lookup")
    /\ UNCHANGED <<mem, tb, prot, lock, published, val, res, xiter, stale>>

RGiveUp ==
    /\ pc[R0] = "r_obs"
    /\ iter >= MaxIter
    /\ Goto(R0, "r_done")
    /\ UNCHANGED <<mem, tb, prot, lock, published, obs, val, res, iter,
                   xiter, stale>>

RLookup ==
    /\ pc[R0] = "r_lookup"
    /\ IF tb["P0"] # "None"
         THEN /\ res' = tb["P0"]
              /\ Goto(R0, "r_check")
         ELSE /\ Goto(R0, "t_lock")
              /\ UNCHANGED res
    /\ UNCHANGED <<mem, tb, prot, lock, published, obs, val, iter, xiter,
                   stale>>

TLock ==
    /\ pc[R0] = "t_lock"
    /\ Free("P0")
    /\ Take("P0", R0)
    /\ IF PROTECT_EARLY /\ tb["P0"] = "None"
         THEN prot' = [prot EXCEPT !["P0"] = TRUE]
         ELSE UNCHANGED prot
    /\ Goto(R0, "t_read")
    /\ UNCHANGED <<mem, tb, published, obs, val, res, iter, xiter, stale>>

TRead ==
    /\ pc[R0] = "t_read"
    /\ val' = mem["P0"]
    /\ Goto(R0, "t_link")
    /\ UNCHANGED <<mem, tb, prot, lock, published, obs, res, iter, xiter,
                   stale>>

TLink ==
    /\ pc[R0] = "t_link"
    /\ IF tb["P0"] = "None"
         THEN /\ tb' = [tb EXCEPT !["P0"] = val]
              /\ res' = val
              /\ prot' = [prot EXCEPT !["P0"] = TRUE]
         ELSE /\ res' = tb["P0"]
              /\ UNCHANGED <<tb, prot>>
    /\ Drop("P0")
    /\ Goto(R0, "r_check")
    /\ UNCHANGED <<mem, published, obs, val, iter, xiter, stale>>

RCheck ==
    /\ pc[R0] = "r_check"
    /\ stale' = (stale \/ (obs /\ res = "Old"))
    /\ Goto(R0, IF obs THEN "r_done" ELSE "r_obs")
    /\ UNCHANGED <<mem, tb, prot, lock, published, obs, val, res, iter, xiter>>

(* ---------------------------- translator X (other code in P1) -------- *)

XLock ==
    /\ pc[X] = "x_lock"
    /\ xiter < XIter
    /\ Free("P1")
    /\ Take("P1", X)
    /\ xiter' = xiter + 1
    /\ Goto(X, "x_unlock")
    /\ UNCHANGED <<mem, tb, prot, published, obs, val, res, iter, stale>>

XUnlock ==
    /\ pc[X] = "x_unlock"
    /\ Drop("P1")
    /\ Goto(X, "x_lock")
    /\ UNCHANGED <<mem, tb, prot, published, obs, val, res, iter, xiter, stale>>

XStop ==
    /\ pc[X] = "x_lock"
    /\ xiter >= XIter
    /\ Goto(X, "x_done")
    /\ UNCHANGED <<mem, tb, prot, lock, published, obs, val, res, iter,
                   xiter, stale>>

Done ==
    /\ pc[W] = "w_done" /\ pc[R0] = "r_done" /\ pc[X] = "x_done"
    /\ UNCHANGED vars

Next ==
    \/ WLock0 \/ WInval0 \/ WLock1 \/ WRelock1 \/ WRelock0 \/ WReinval0
    \/ WInval1 \/ WStore \/ WPublish
    \/ RObs \/ RGiveUp \/ RLookup \/ TLock \/ TRead \/ TLink \/ RCheck
    \/ XLock \/ XUnlock \/ XStop
    \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ \A p \in Pages : mem[p] \in {"Old", "New"}
    /\ \A p \in Pages : tb[p] \in {"None", "Old", "New"}
    /\ \A p \in Pages : lock[p] \in {W, R0, X, "none"}

NoStaleTB == published => \A p \in Pages : tb[p] # "Old"
NoStaleExec == ~stale
=============================================================================
