--------------------------- MODULE SmcBqlDeadlock ---------------------------
(***************************************************************************)
(* H1: a store crosses from RAM code page P into an MMIO page.  With       *)
(* STORE_GUARD the writer vCPU keeps P locked after notdirty_write() and   *)
(* then takes the BQL in do_st_mmio_leN() (BQL_LOCK_GUARD).  A BQL holder  *)
(* that writes guest RAM in P (fw_cfg DMA in its MMIO/port handler:        *)
(* dma_memory_write -> invalidate_and_set_dirty ->                         *)
(* tb_invalidate_phys_range -> page_collection_lock) waits for P.          *)
(*                                                                         *)
(* P holds two TBs: TbA overlaps the store, TbB does not.  The writer only *)
(* removes TbA, so P stays write-protected for code when TbB exists, and  *)
(* the DMA write then needs P's lock.  Deadlock checking (TLC's default)  *)
(* finds the cycle; Done marks the normal end.                            *)
(*                                                                         *)
(* Switch: GUARD (patch 5).                                                *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS GUARD

W == "w"
D == "d"

VARIABLES
    tbA, tbB,   \* BOOLEAN: the TB exists
    prot,       \* P write-protected for code
    lock,       \* P's page lock holder or "none"
    bql,        \* BQL holder or "none"
    pc

vars == <<tbA, tbB, prot, lock, bql, pc>>

Init ==
    /\ tbA \in BOOLEAN /\ tbB \in BOOLEAN
    /\ prot = (tbA \/ tbB)
    /\ lock = "none" /\ bql = "none"
    /\ pc = [p \in {W, D} |-> IF p = W THEN "w_test" ELSE "d_bql"]

Goto(p, l) == pc' = [pc EXCEPT ![p] = l]

(* ---------------------------- writer vCPU ---------------------------- *)

WTest ==
    /\ pc[W] = "w_test"
    /\ Goto(W, IF prot THEN "w_lock" ELSE "w_store_ram")
    /\ UNCHANGED <<tbA, tbB, prot, lock, bql>>

WLock ==
    /\ pc[W] = "w_lock"
    /\ lock = "none"
    /\ lock' = W
    /\ Goto(W, "w_inval")
    /\ UNCHANGED <<tbA, tbB, prot, bql>>

\* Invalidate the TBs the store overlaps; unprotect only if none is left.
WInval ==
    /\ pc[W] = "w_inval"
    /\ tbA' = FALSE
    /\ prot' = tbB
    /\ lock' = IF GUARD THEN lock ELSE "none"
    /\ Goto(W, "w_store_ram")
    /\ UNCHANGED <<tbB, bql>>

WStoreRam ==
    /\ pc[W] = "w_store_ram"
    /\ Goto(W, "w_mmio")
    /\ UNCHANGED <<tbA, tbB, prot, lock, bql>>

\* do_st_mmio_leN(): BQL_LOCK_GUARD().
WMmio ==
    /\ pc[W] = "w_mmio"
    /\ bql = "none"
    /\ bql' = W
    /\ Goto(W, "w_mmio_done")
    /\ UNCHANGED <<tbA, tbB, prot, lock>>

\* Leave the MMIO access, then the guard scope.
WMmioDone ==
    /\ pc[W] = "w_mmio_done"
    /\ bql' = "none"
    /\ lock' = IF lock = W THEN "none" ELSE lock
    /\ Goto(W, "w_done")
    /\ UNCHANGED <<tbA, tbB, prot>>

(* ---------------------------- BQL holder doing DMA into P ------------ *)

DBql ==
    /\ pc[D] = "d_bql"
    /\ bql = "none"
    /\ bql' = D
    /\ Goto(D, "d_write")
    /\ UNCHANGED <<tbA, tbB, prot, lock>>

\* address_space_write(): memcpy, then invalidate_and_set_dirty(), which
\* invalidates only if the code bit is still clean.
DWrite ==
    /\ pc[D] = "d_write"
    /\ Goto(D, IF prot THEN "d_lock" ELSE "d_unbql")
    /\ UNCHANGED <<tbA, tbB, prot, lock, bql>>

DLock ==
    /\ pc[D] = "d_lock"
    /\ lock = "none"
    /\ lock' = D
    /\ Goto(D, "d_inval")
    /\ UNCHANGED <<tbA, tbB, prot, bql>>

\* The DMA hits TbB's bytes.
DInval ==
    /\ pc[D] = "d_inval"
    /\ tbB' = FALSE
    /\ prot' = tbA
    /\ lock' = "none"
    /\ Goto(D, "d_unbql")
    /\ UNCHANGED <<tbA, bql>>

DUnbql ==
    /\ pc[D] = "d_unbql"
    /\ bql' = "none"
    /\ Goto(D, "d_done")
    /\ UNCHANGED <<tbA, tbB, prot, lock>>

Done ==
    /\ pc[W] = "w_done" /\ pc[D] = "d_done"
    /\ UNCHANGED vars

Next ==
    \/ WTest \/ WLock \/ WInval \/ WStoreRam \/ WMmio \/ WMmioDone
    \/ DBql \/ DWrite \/ DLock \/ DInval \/ DUnbql
    \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ lock \in {W, D, "none"} /\ bql \in {W, D, "none"}
=============================================================================
