(* entry.sml -- runs every deterministic suite and exits with a status code.
   Only what needs no server is covered; exchanging data over a socket is out of
   scope for the byte-identical guarantee. *)

fun runAllSuites () =
  ( Harness.reset ()
  ; PortTests.run ()
  ; RedirectTests.run ()
  ; InterimTests.run ()
  ; SendTests.run ()
  ; ErrorTests.run ()
  ; Harness.run () )

fun main () =
  OS.Process.exit
    (if runAllSuites () then OS.Process.success else OS.Process.failure)
