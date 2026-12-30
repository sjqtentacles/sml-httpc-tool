(* httpc_tool.sig

   The IMPURE, quarantined socket driver for the pure sml-httpc state machine.

   This is a TOOL, not a pure library. It opens real TCP sockets (Basis
   Socket / INetSock / NetHostDB), performs blocking network I/O, and is
   therefore:
     - NOT deterministic (its result depends on a live network and remote host);
     - NOT part of the dual-compiler byte-identical purity guarantee;
     - tested only by smoke / integration, never in the deterministic suite.

   All of the protocol logic -- request building, response framing, chunked
   reassembly, keep-alive and redirect decisions -- lives in the pure
   `sml-httpc` core. This module is only the thin byte-pump that connects it to
   a socket. TLS is out of scope (plain HTTP only) until an `sml-tls` exists. *)

signature HTTPC_TOOL =
sig
  exception ToolError of string

  type request =
    { method : string, url : string, headers : (string * string) list, body : string }

  (* Parse a TCP port from a "host:port" authority. Pure and deterministic.
     Accepts exactly 1 to 5 ASCII digits with a value of at most 65535 and
     returns NONE for anything else: empty, signed, padded with spaces, followed
     by other text, or out of range. Never raises, on either compiler. *)
  val parsePort : string -> int option

  (* Pure: `feedFinal method conn bytes` is `Httpc.feed conn bytes` for a request
     with this method, except that interim responses (1xx other than 101) are
     dropped and the bytes after them decoded, and that a malformed length on
     which the decoder raises gives Failed. *)
  val feedFinal : string -> Httpc.conn -> string -> Httpc.progress

  (* `sendAll send bytes` calls `send` on what is left of `bytes` until all of it
     has been taken. `send` returns how many bytes it took, as Socket.sendVec
     does. Raises ToolError if it takes none. *)
  val sendAll : (Word8VectorSlice.slice -> int) -> Word8VectorSlice.slice -> unit

  (* Pure: the request to send next when `response` redirects `request` to the
     absolute URL `target`. A 303 switches to GET (a HEAD stays HEAD) and drops
     the body with the headers that describe it; other redirects keep the method
     and body. A caller-supplied Host, Authorization, Proxy-Authorization and
     Cookie are dropped when the scheme, host or port changes. *)
  val redirectRequest :
    { request : request, response : Http.response, target : string } -> request

  (* Open a TCP connection to the URL's host, send the request, drive the pure
     decoder over the received bytes, and return the decoded final response
     (interim 1xx responses are skipped). Plain HTTP only (no TLS): any other
     scheme is refused before connecting. Does NOT follow redirects. Raises
     ToolError on a bad URL, an unsupported scheme, or a DNS, connect, send,
     receive or protocol failure. *)
  val fetch : request -> Http.response

  (* As `fetch`, but follow up to `maxRedirects` 3xx redirects, each with the
     request given by `redirectRequest`. A redirect to an https URL raises
     ToolError. *)
  val fetchFollow : int -> request -> Http.response
end
