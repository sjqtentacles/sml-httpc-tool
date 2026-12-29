(* test_port.sml -- deterministic tests for the parts of the otherwise impure
   socket tool that need no server: parsing a TCP port from a "host:port"
   authority, building the request for a redirect, stepping over interim
   responses, and the failures of fetch. Exchanging data over a real socket is
   not part of the byte-identical purity guarantee and is not exercised here.

   The port comes from the request URL (untrusted input). On this toolchain
   MLton's Int is 32-bit and Poly/ML's is 63-bit (both fixed width; only IntInf
   is arbitrary), so an unchecked Int.fromString raises Overflow on MLton for a
   value past 2^31 while Poly/ML would accept it -- a crash and a cross-compiler
   divergence. parsePort must instead return NONE for any out-of-range value. *)

structure PortTests =
struct
  open Harness

  (* Evaluate parsePort but turn a raise into a sentinel so a crash surfaces as
     a clean FAIL rather than aborting the binary. *)
  fun safePort s = (case HttpcTool.parsePort s of
                        SOME p => SOME p | NONE => NONE) handle _ => SOME ~999

  fun run () =
    let
      val () = section "parsePort: normal ports"
      val () = checkBool "80 parses"    (true, safePort "80" = SOME 80)
      val () = checkBool "443 parses"   (true, safePort "443" = SOME 443)
      val () = checkBool "8080 parses"  (true, safePort "8080" = SOME 8080)
      val () = checkBool "65535 parses" (true, safePort "65535" = SOME 65535)

      val () = section "parsePort: rejected without raising"
      val () = checkBool "empty -> NONE"       (true, safePort "" = NONE)
      val () = checkBool "non-numeric -> NONE" (true, safePort "http" = NONE)

      val () = section "parsePort: oversized (untrusted numeric input)"
      (* Just past 2^31: raises Overflow on MLton with an unchecked parse. *)
      val () = checkBool "2147483648 (2^31) -> NONE" (true, safePort "2147483648" = NONE)
      (* A 12-digit value: far past any fixed-width Int on MLton. *)
      val () = checkBool "999999999999 (12 digits) -> NONE" (true, safePort "999999999999" = NONE)
      (* Past 2^63 as well, so Poly/ML's wider Int would also overflow. *)
      val () = checkBool "99999999999999999999 (20 digits) -> NONE"
                 (true, safePort "99999999999999999999" = NONE)

      val () = section "parsePort: only 1-5 digits up to 65535"
      val () = checkBool "0 parses"          (true, safePort "0" = SOME 0)
      val () = checkBool "65536 -> NONE"     (true, safePort "65536" = NONE)
      val () = checkBool "70000 -> NONE"     (true, safePort "70000" = NONE)
      val () = checkBool "80abc -> NONE"     (true, safePort "80abc" = NONE)
      val () = checkBool "-1 -> NONE"        (true, safePort "-1" = NONE)
      val () = checkBool "~1 -> NONE"        (true, safePort "~1" = NONE)
      val () = checkBool "+80 -> NONE"       (true, safePort "+80" = NONE)
      val () = checkBool "\" 80\" -> NONE"   (true, safePort " 80" = NONE)
      val () = checkBool "\"80 \" -> NONE"   (true, safePort "80 " = NONE)
    in () end
end

(* What the next hop of a redirect is sent (pure). *)
structure RedirectTests =
struct
  open Harness

  fun next (method, url, headers, body) status target =
    HttpcTool.redirectRequest
      { request = {method = method, url = url, headers = headers, body = body}
      , response = Http.redirectWith status target, target = target }

  fun names (r : HttpcTool.request) = List.map #1 (#headers r)

  val headers =
    [ ("Host", "a"), ("content-length", "3"), ("Content-Type", "text/plain")
    , ("Content-Encoding", "gzip"), ("Transfer-Encoding", "chunked")
    , ("Authorization", "Bearer t"), ("Proxy-Authorization", "Basic x")
    , ("COOKIE", "c=1"), ("Accept", "*/*") ]
  val post = ("POST", "http://a/x", headers, "abc")

  fun run () =
    let
      val () = section "redirectRequest: 303"
      val r = next post 303 "http://a/y"
      val () = checkString "POST becomes GET" ("GET", #method r)
      val () = checkString "url is the target" ("http://a/y", #url r)
      val () = checkString "body is dropped" ("", #body r)
      val () = checkStringList "body headers are dropped"
        (["Host", "Authorization", "Proxy-Authorization", "COOKIE", "Accept"], names r)
      val () = checkString "HEAD stays HEAD"
        ("HEAD", #method (next ("HEAD", "http://a/x", [], "") 303 "http://a/y"))

      val () = section "redirectRequest: 307"
      val r = next post 307 "http://a/y"
      val () = checkString "method is kept" ("POST", #method r)
      val () = checkString "body is kept" ("abc", #body r)
      val () = checkStringList "every header is kept"
        (List.map #1 headers, names r)
      val () = checkStringList "Host and credentials go when the host changes"
        (["content-length", "Content-Type", "Content-Encoding", "Transfer-Encoding",
          "Accept"], names (next post 307 "http://b/y"))

      val () = section "redirectRequest: credentials stay on their origin"
      fun auth from to =
        List.exists (fn n => n = "Authorization")
          (names (next ("GET", from, headers, "") 302 to))
      val () = checkStringList "none survive a change of host"
        (["Accept"], names (next post 303 "http://b/y"))
      val () = checkBool "other host"      (false, auth "http://a/x" "http://b/x")
      val () = checkBool "subdomain"       (false, auth "http://a.test/" "http://b.a.test/")
      val () = checkBool "other port"      (false, auth "http://a/x" "http://a:8080/x")
      val () = checkBool "other scheme"    (false, auth "http://a:443/x" "https://a/x")
      val () = checkBool "host is only in the userinfo"
        (false, auth "http://a/x" "http://a@b/x")
      val () = checkBool "default port spelled out" (true, auth "http://a/x" "http://a:80/y")
      val () = checkBool "case of scheme and host"  (true, auth "http://a/x" "HTTP://A/y")
    in () end
end

(* Interim responses (pure). *)
structure InterimTests =
struct
  open Harness

  fun decode method chunks =
    let
      fun go (_, []) = "need more"
        | go (conn, c :: cs) =
            (case HttpcTool.feedFinal method conn c of
                 Httpc.Complete {response, ...} =>
                   Int.toString (#status response) ^ " " ^ #body response
               | Httpc.NeedMore conn' => go (conn', cs)
               | Httpc.Failed m => "failed: " ^ m)
    in go (Httpc.newConnForMethod method, chunks) end

  val early = "HTTP/1.1 103 Early Hints\r\nLink: </s.css>\r\n\r\n"
  val ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi"

  fun run () =
    let
      val () = section "feedFinal: interim responses"
      val () = checkString "103 then 200 in one read" ("200 hi", decode "GET" [early ^ ok])
      val () = checkString "103 then 200 in two reads" ("200 hi", decode "GET" [early, ok])
      val () = checkString "two interim responses"
        ("200 hi", decode "GET" ["HTTP/1.1 100 Continue\r\n\r\n" ^ early ^ ok])
      val () = checkString "a HEAD response still has no body"
        ("200 ", decode "HEAD" [early ^ ok])
      val () = checkString "103 alone is not a response" ("need more", decode "GET" [early])
      val () = checkString "101 is final"
        ("101 ", decode "GET" ["HTTP/1.1 101 Switching Protocols\r\n\r\n" ^ ok])
      val () = checkString "200 is untouched" ("200 hi", decode "GET" [ok])

      val () = section "feedFinal: malformed lengths fail without raising"
      fun safely chunks = decode "GET" chunks handle _ => "raised"
      fun withLength n = "HTTP/1.1 200 OK\r\nContent-Length: " ^ n ^ "\r\n\r\nhi"
      fun withChunk n =
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" ^ n ^ "\r\nhi\r\n0\r\n\r\n"
      val () = checkString "Content-Length: -5"
        ("failed: negative Content-Length", safely [withLength "-5"])
      val () = checkString "after an interim response"
        ("failed: negative Content-Length", safely [early ^ withLength "-5"])
      val () = checkString "chunk size past 64 bits"
        ("failed: malformed chunked body", safely [withChunk "FFFFFFFFFFFFFFFFFFFF"])
      (* too big for MLton's int, but a size Poly/ML goes on waiting for *)
      val () = checkBool "chunk size FFFFFFFFFF does not raise"
        (true, safely [withChunk "FFFFFFFFFF"] <> "raised")
      val () = checkString "a good chunk" ("200 hi", safely [withChunk "2"])
    in () end
end

(* Sending through a socket that takes only part of the data at a time. *)
structure SendTests =
struct
  open Harness

  (* what arrives, and in how many calls, when at most `limit` bytes are taken *)
  fun deliver limit s =
    let
      val got = ref ([] : string list)
      fun send slice =
        let
          val n = Int.min (limit, Word8VectorSlice.length slice)
          val part = Word8VectorSlice.subslice (slice, 0, SOME n)
        in got := Byte.bytesToString (Word8VectorSlice.vector part) :: !got; n end
    in
      HttpcTool.sendAll send (Word8VectorSlice.full (Byte.stringToBytes s));
      String.concat (List.rev (!got)) ^ " in " ^ Int.toString (List.length (!got))
    end
    handle HttpcTool.ToolError m => m

  fun run () =
    let
      val () = section "sendAll: short writes"
      val () = checkString "5 bytes at a time" ("GET / HTTP/1.1 in 3", deliver 5 "GET / HTTP/1.1")
      val () = checkString "exact multiple" ("0123456789 in 2", deliver 5 "0123456789")
      val () = checkString "all at once" ("GET / HTTP/1.1 in 1", deliver 100 "GET / HTTP/1.1")
      val () = checkString "nothing to send" (" in 0", deliver 5 "")
      val () = checkString "a socket that takes nothing"
        ("send failed: no data accepted", deliver 0 "GET")
    in () end
end

(* Failures of fetch that need no server. *)
structure ErrorTests =
struct
  open Harness

  fun outcome url =
    ( ignore (HttpcTool.fetch {method = "GET", url = url, headers = [], body = ""})
    ; "response" )
    handle HttpcTool.ToolError m => m
         | _ => "another exception"

  (* the reason after "connect failed" is the operating system's wording *)
  fun toColon s = Substring.string (Substring.takel (fn c => c <> #":") (Substring.full s))

  (* a loopback port that is bound but not listening refuses connections *)
  fun withClosedPort f =
    let
      val sock : Socket.passive INetSock.stream_sock = INetSock.TCP.socket ()
      val local' = valOf (NetHostDB.getByName "127.0.0.1")
      val () = Socket.bind (sock, INetSock.toAddr (NetHostDB.addr local', 0))
      val (_, port) = INetSock.fromAddr (Socket.Ctl.getSockName sock)
      val r = f port
    in Socket.close sock; r end

  fun run () =
    let
      val () = section "fetch: every failure is a ToolError"
      val () = checkString "https is refused, not sent in cleartext"
        ("unsupported scheme: https", outcome "https://127.0.0.1:1/login")
      val () = checkString "other schemes too"
        ("unsupported scheme: ftp", outcome "ftp://127.0.0.1:1/f")
      val () = checkString "no scheme and no host"
        ("bad URL: URL has no authority (host)", outcome "example.com/x")
      val () = checkString "host:port read as a scheme"
        ("unsupported scheme: localhost", outcome "localhost:8080/x")
      val () = checkString "bad port" ("bad port: 80abc", outcome "http://127.0.0.1:80abc/")
      val () = checkString "port out of range" ("bad port: 65536", outcome "http://127.0.0.1:65536/")
      val () = checkString "port 0" ("bad port: 0", outcome "http://127.0.0.1:0/")
      val () = checkString "bad port after user information"
        ("bad port: x", outcome "http://u:1@127.0.0.1:x/")
      val () = checkString "bad port of an IPv6 host" ("bad port: 1x", outcome "http://[::1]:1x/")
      val () = checkString "bad host with a good port"
        ("bad URL: URL has an empty host", outcome "http://:80/")
      val () = checkString "connection refused"
        ("connect failed", withClosedPort (fn p =>
           toColon (outcome ("http://127.0.0.1:" ^ Int.toString p ^ "/"))))
    in () end
end
