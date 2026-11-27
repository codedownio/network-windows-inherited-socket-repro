# network on Windows: a receive returns end of stream when a child process has inherited the socket

With WinIO (`--io-manager=native`), `recv` on a socket from `socket` (as opposed to `accept`) can
return an empty `ByteString`, meaning end of stream, although the peer sent data and the connection
is open. This happens when a child process inherited the socket and has exited, and the RTS then
retires the worker OS thread that started the receive.

## Running it

On Windows, with GHC 9.14:

```
cabal run repro -- 50
cabal run repro --project-file=cabal.project.no-inherit -- 50
cabal run repro --project-file=cabal.project.reissue -- 50
```

The three project files build `network` master (c995641) and the two fixes,
[`windows-socket-no-inherit`](https://github.com/codedownio/network/tree/windows-socket-no-inherit)
and [`winio-reissue-cancelled`](https://github.com/codedownio/network/tree/winio-reissue-cancelled),
each with its generated `configure` added, since a git checkout doesn't have one.

Each trial makes a connected pair of loopback sockets: one from `socket` and `connect`, one from
`accept`. In half the trials, a child process (`cmd /c exit`) inherits whatever is inheritable and
exits. Then a thread starts `recv` with nothing to read yet. Many concurrent safe foreign calls make
the RTS start worker OS threads and then retire the spare ones, which usually includes the one that
started the `recv`. Then the peer sends a byte.

`network` master (c995641):

```
recv on the Connected socket, after a child process that inherited it exited: 50 trials, issuing OS thread exited in 26
  Received: 24 (issuing thread exited in 0)
  SpuriousEof: 26 (issuing thread exited in 26)
  TimedOut: 0 (issuing thread exited in 0)
recv on the Accepted socket, after a child process that inherited it exited: 50 trials, issuing OS thread exited in 33
  Received: 50 (issuing thread exited in 33)
  SpuriousEof: 0 (issuing thread exited in 0)
  TimedOut: 0 (issuing thread exited in 0)
recv on the Connected socket, no child process: 50 trials, issuing OS thread exited in 36
  Received: 50 (issuing thread exited in 36)
  SpuriousEof: 0 (issuing thread exited in 0)
  TimedOut: 0 (issuing thread exited in 0)
recv on the Accepted socket, no child process: 50 trials, issuing OS thread exited in 45
  Received: 50 (issuing thread exited in 45)
  SpuriousEof: 0 (issuing thread exited in 0)
  TimedOut: 0 (issuing thread exited in 0)
```

Every receive on the `connect`ed socket whose issuing thread was retired after the child exited
returned end of stream. The `accept`ed socket is already made non-inheritable, and never did.

With the `socket` fix, `windows-socket-no-inherit` (all four cases):

```
recv on the Connected socket, after a child process that inherited it exited: 50 trials, issuing OS thread exited in 30
  Received: 50 (issuing thread exited in 30)
  SpuriousEof: 0 (issuing thread exited in 0)
  TimedOut: 0 (issuing thread exited in 0)
```

With the reissue fix, `winio-reissue-cancelled`, the result is also 200 of 200 received.

## Why

Windows normally cancels a thread's pending I/O when the thread exits. I/O on a handle associated
with an I/O completion port is exempt ("thread-agnostic I/O"), which is why WinIO normally doesn't
notice the RTS retiring worker threads. The exemption is lost once another process closes its handle
to the socket: the kernel's close procedure marks the file object `FO_QUEUE_IRP_TO_THREAD`, and every
operation started after that is queued to its issuing thread and cancelled when the thread exits.

The cancelled receive completes with `STATUS_CANCELLED`. `recvBuf` maps `WSA_OPERATION_ABORTED` to a
result of 0 bytes, which is end of stream.

`c/thread-agnostic-io.c` shows the Windows behaviour without GHC, and
https://github.com/codedownio/ghc-winio-shared-handle-repro shows the same failure for an ordinary
`Handle`, with the kernel details.
