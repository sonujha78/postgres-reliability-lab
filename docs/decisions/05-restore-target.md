# Decision 05: restore target (new cluster or in place)

**Options.** Recover into a new cluster, or overwrite the damaged cluster in place.

**Choice.** Always a new cluster. The scripts refuse a recovery whose name is the live cluster's, or does not start with `dbl`.

**Reason.** The damaged cluster is evidence, and an in-place restore destroys it; a wrong target time (a time zone mix-up is the classic cause) would otherwise destroy the only copy. A new cluster lets the result be verified before anything depends on it, and the data can then be brought back selectively. GD3 did exactly that: recovery to one second before the drop into `dblgd3`, verified against the ledger (189 rows, same md5, 0 lost), the table loaded back into the live cluster with `pg_dump -t` in 2 s, the live pods untouched.

**Two rules that came with it.** A recovered cluster that archives must use a new `serverName` (GD8 used `dblcluster2`, the old archive `dblcluster` stayed untouched), otherwise it can overwrite the original archive; the throwaway restores simply have archiving off. And the target time is written in UTC with a `Z`.

**What is given up.** Time and resources: an extra cluster, an extra step to bring data back, and an application switch-over when the whole database is recovered (GD8 rebuilt it under the original cluster name only because the whole namespace was gone).

**Revisit when.** Never for production data; for a disposable environment the in-place path is faster.
