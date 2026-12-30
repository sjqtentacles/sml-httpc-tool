(* httpc_tool.sml -- impure TCP socket driver around the pure Httpc core.

   IMPURE / quarantined: opens sockets, blocks on the network, non-deterministic.
   Keep all protocol logic in the pure core; this file is only byte transport. *)

structure HttpcTool :> HTTPC_TOOL =
struct
  exception ToolError of string

  type request =
    { method : string, url : string, headers : (string * string) list, body : string }

  (* string <-> Word8Vector for the socket API (one char per byte, 0-255). *)
  fun toBytes s =
    Word8Vector.tabulate (String.size s, fn i =>
      Word8.fromInt (Char.ord (String.sub (s, i))))

  fun fromBytes v =
    CharVector.tabulate (Word8Vector.length v, fn i =>
      Char.chr (Word8.toInt (Word8Vector.sub (v, i))))

  (* Split "host:port" (port always present -- buildRequest fills the default).
     Handles [ipv6]:port literals. *)
  fun splitHostPort hp =
    let
      fun lastColon s =
        let fun go i = if i < 0 then NONE
                       else if String.sub (s, i) = #":" then SOME i else go (i - 1)
        in go (String.size s - 1) end
    in
      if String.size hp > 0 andalso String.sub (hp, 0) = #"[" then
        (case CharVector.findi (fn (_, c) => c = #"]") hp of
           SOME (j, _) =>
             let val host = String.substring (hp, 1, j - 1) (* strip [ ] *)
                 val rest = String.extract (hp, j + 1, NONE)
                 val port = if String.size rest > 0 andalso String.sub (rest, 0) = #":"
                            then String.extract (rest, 1, NONE) else ""
             in (host, port) end
         | NONE => (hp, ""))
      else
        (case lastColon hp of
           SOME i => (String.substring (hp, 0, i), String.extract (hp, i + 1, NONE))
         | NONE => (hp, ""))
    end

  (* 1 to 5 ASCII digits, at most 65535. The length bound keeps the value far
     inside MLton's 32-bit Int, so nothing here can raise Overflow. *)
  fun parsePort portStr =
    let
      val digits = CharVector.all (fn c => c >= #"0" andalso c <= #"9") portStr
      val n = String.size portStr
    in
      if n < 1 orelse n > 5 orelse not digits then NONE
      else
        let val p = CharVector.foldl
                      (fn (c, acc) => acc * 10 + (Char.ord c - Char.ord #"0")) 0 portStr
        in if p <= 65535 then SOME p else NONE end
    end

  (* run f, reporting an operating-system error as a ToolError *)
  fun system what f =
    f () handle OS.SysErr (m, _) => raise ToolError (what ^ ": " ^ m)

  fun resolve host =
    case system "cannot resolve host" (fn () => NetHostDB.getByName host) of
      SOME e => NetHostDB.addr e
    | NONE => raise ToolError ("cannot resolve host: " ^ host)

  (* An interim (1xx) response precedes the final one on the same connection:
     drop it and decode what follows. 101 is final, it ends HTTP there. *)
  fun feedFinal method conn bytes =
    case Httpc.feed conn bytes of
      progress as Httpc.Complete {response, leftover, ...} =>
        if #status response >= 100 andalso #status response < 200
           andalso #status response <> 101
        then feedFinal method (Httpc.newConnForMethod method) leftover
        else progress
    | progress => progress

  (* A socket may take only part of what it is given (Poly/ML's does once the
     system's buffer is full), so offer the rest until nothing is left. *)
  fun sendAll send slice =
    if Word8VectorSlice.length slice = 0 then ()
    else
      let val n = send slice
      in
        if n < 1 then raise ToolError "send failed: no data accepted"
        else sendAll send (Word8VectorSlice.subslice (slice, n, NONE))
      end

  (* Send a request's bytes and drive the pure decoder to a complete response. *)
  fun exchange (method, hostport, bytes) =
    let
      val (host, portStr) = splitHostPort hostport
      val port = case parsePort portStr of
                   SOME p => p
                 | NONE => raise ToolError ("bad port: " ^ portStr)
      val addr = INetSock.toAddr (resolve host, port)
      val sock = system "cannot open a socket" (fn () => INetSock.TCP.socket ())
    in
      let
        val () = system "connect failed" (fn () => Socket.connect (sock, addr))
        (* A server may answer (413, 401) and close before it has read the whole
           request, which makes the send fail: look for its response first. *)
        val sendError =
          (system "send failed" (fn () =>
             sendAll (fn rest => Socket.sendVec (sock, rest))
                     (Word8VectorSlice.full (toBytes bytes)));
           NONE)
          handle e as ToolError _ => SOME e
        fun pump conn =
          let val chunk = system "receive failed" (fn () => Socket.recvVec (sock, 65536))
          in
            if Word8Vector.length chunk = 0 then
              (* peer closed: signal end-of-stream to the pure core *)
              (case Httpc.finish conn of
                 Httpc.Complete r => #response r
               | Httpc.Failed m => raise ToolError ("incomplete response: " ^ m)
               | Httpc.NeedMore _ => raise ToolError "connection closed mid-response")
            else
              (case feedFinal method conn (fromBytes chunk) of
                 Httpc.Complete r => #response r
               | Httpc.NeedMore cn => pump cn
               | Httpc.Failed m => raise ToolError ("protocol error: " ^ m))
          end
        val resp = pump (Httpc.newConnForMethod method)
                   handle e => raise getOpt (sendError, e)
      in
        Socket.close sock; resp
      end handle e => (Socket.close sock handle _ => (); raise e)
    end

  (* The port written in the URL if it is not one to connect to. *)
  fun badPort url =
    case #authority (Uri.parse url) of
      NONE => NONE
    | SOME auth =>
        let
          val hostport = List.last (String.fields (fn c => c = #"@") auth)
          val (_, portStr) = splitHostPort hostport
        in
          if portStr = "" then NONE   (* the default port *)
          else case parsePort portStr of
                 NONE => SOME portStr
               | SOME p => if p = 0 then SOME portStr else NONE
        end

  (* buildRequest refuses a bad port without naming it, so name it here. *)
  fun build (req : request) =
    Httpc.buildRequest req
    handle Httpc.Httpc m =>
      raise ToolError (case badPort (#url req) of
                         SOME p => "bad port: " ^ p
                       | NONE => "bad URL: " ^ m)

  fun lower s = String.map Char.toLower s

  (* No TLS: anything but http would go out in cleartext to the wrong service.
     A URL without a scheme ("//host/path") counts as http, as in buildRequest. *)
  fun fetch (req : request) =
    let
      val () = case #scheme (Uri.parse (#url req)) of
                 NONE => ()
               | SOME s => if lower s = "http" then ()
                           else raise ToolError ("unsupported scheme: " ^ s)
      val {hostport, bytes} = build req
    in exchange (#method req, hostport, bytes) end

  (* scheme, host and port, as the connection for this URL would use them *)
  fun origin url =
    let
      val scheme = case #scheme (Uri.parse url) of SOME s => lower s | NONE => "http"
      val {hostport, ...} =
        Httpc.buildRequest {method = "GET", url = url, headers = [], body = ""}
    in SOME (scheme, lower hostport) end
    handle Httpc.Httpc _ => NONE

  fun redirectRequest {request : request, response : Http.response, target} =
    let
      val seeOther = #status response = 303
      val method =
        if seeOther andalso lower (#method request) <> "head" then "GET"
        else #method request
      val sameOrigin =
        case (origin (#url request), origin target) of
          (SOME a, SOME b) => a = b
        | _ => false
      val dropped =
        (if seeOther
           then ["content-length", "content-type", "content-encoding",
                 "content-language", "content-location", "transfer-encoding"]
           else [])
        @ (if sameOrigin then []
           else ["host", "authorization", "proxy-authorization", "cookie"])
      fun keep (name, _) = not (List.exists (fn d => d = lower name) dropped)
    in
      { method = method, url = target
      , headers = List.filter keep (#headers request)
      , body = if seeOther then "" else #body request }
    end

  fun fetchFollow maxRedirects (req : request) =
    let
      fun go (req, n) =
        let val resp = fetch req
        in
          if n <= 0 then resp
          else case Httpc.redirectTarget {request = req, response = resp} of
                 NONE => resp
               | SOME url' =>
                   go (redirectRequest {request = req, response = resp, target = url'}, n - 1)
        end
    in go (req, maxRedirects) end
end
