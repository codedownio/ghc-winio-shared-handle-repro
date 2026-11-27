# WinIO: I/O on a handle shared with another process fails when its OS thread is retired

With the native I/O manager (`--io-manager=native`), a read or write on a `Handle` fails with
`ERROR_OPERATION_ABORTED` ("The I/O operation has been aborted because of either a thread exit or an
application request") if another process has closed its copy of the handle, and the RTS then
retires the worker OS thread that issued the operation.

Nothing in the program cancelled the operation. Windows did, because the thread exited.

## Running it

On Windows, with GHC 9.14 (any WinIO GHC should do):

```
cabal run repro -- 50
```

Each trial opens a named pipe's client end with `openFile`, so it's an ordinary native-I/O-manager
`Handle`. In half the trials, the handle is made inheritable and a child process (`cmd /c exit`)
inherits it and exits. Then a thread starts `hGetSome` on the pipe with nothing to read yet. Many
concurrent safe foreign calls make the RTS start worker OS threads and then retire the spare ones,
which usually includes the one that issued the read. Then a byte is written to the pipe.

```
hGetSome on a pipe Handle, after a child process that inherited it exited: 50 trials, issuing OS thread exited in 28
  Received: 22 (issuing thread exited in 0)
  Eof: 0 (issuing thread exited in 0)
  TimedOut: 0 (issuing thread exited in 0)
  Failed: 28 (issuing thread exited in 28)
    e.g. \\.\pipe\ghc-winio-shared-handle-repro-1: hGetBufSome: invalid argument (The I/O operation has been aborted because of either a thread exit or an application request.)
hGetSome on a pipe Handle, no child process: 50 trials, issuing OS thread exited in 27
  Received: 50 (issuing thread exited in 27)
  Eof: 0 (issuing thread exited in 0)
  TimedOut: 0 (issuing thread exited in 0)
  Failed: 0 (issuing thread exited in 0)
```

Every read whose issuing thread was retired after the child exited failed. No read failed without
the child.

## Why

Windows normally cancels a thread's pending I/O when the thread exits. I/O on a handle associated
with an I/O completion port is the exception ("thread-agnostic I/O"): the I/O manager queues the IRP
to the file object rather than to the thread. That is why WinIO normally doesn't notice the RTS
retiring worker threads.

The exception doesn't hold once another process has closed its handle to the same file object. In
`ntoskrnl` (10.0.26100):

- `IopCloseFile` is the close procedure for a file object handle. When a process closes its last
  handle while another process still holds one (`SystemHandleCount != 1`), it calls
  `IopCleanupProcessResources`. That calls `IopCancelIrpsInFileObjectList(..., TRUE)`, which cancels
  the closing process's IRPs and sets `FO_QUEUE_IRP_TO_THREAD` (`0x400`) on the file object. The flag
  is never cleared.
- `IopSynchronousServiceTail` queues an IRP with `IopQueueIrpToFileObject` when the file object has a
  completion port. `IopQueueIrpToFileObject` fails when `FO_QUEUE_IRP_TO_THREAD` is set, and the IRP
  is then queued to the issuing thread with `IopQueueThreadIrp`.
- When that thread exits, `PspExitThread` calls `IoCancelThreadIo`, which cancels it.

An ETW trace (the `Microsoft-Windows-Winsock-AFD` provider with stacks, in a program using sockets)
shows the cancellation on the exiting thread:

```
afd.sys!AfdTLCancelReceive
ntoskrnl.exe!IoCancelIrp
ntoskrnl.exe!IoCancelThreadIo
ntoskrnl.exe!PspExitThread
ntoskrnl.exe!PspTerminateThreadByPointer
ntoskrnl.exe!NtTerminateThread
```

A handle becomes shared in several ways: it's inheritable when a child process is created, it's
duplicated into another process, or it was inherited from the parent. `openFile` creates handles that
aren't inheritable, but sockets from the `network` package were (see
https://github.com/codedownio/network/tree/windows-socket-no-inherit), and any library or program
can share a handle.

`c/thread-agnostic-io.c` shows the Windows behaviour without GHC, on sockets:

| | Socket | Sequence | Receive |
|-|-|-|-|
| A | associated with an IOCP | receive pending, `CancelIoEx` | cancelled |
| B | not associated with an IOCP | receive pending, issuing thread exits | cancelled |
| C | associated with an IOCP | receive pending, issuing thread exits | completes |
| D | associated with an IOCP, inheritable | a child inherits it and exits, then receive pending, issuing thread exits | cancelled |
| E | associated with an IOCP, not inheritable | a child runs and exits, then receive pending, issuing thread exits | completes |

## What GHC could do

The I/O manager knows whether it cancelled a request itself. A request that completes with
`ERROR_OPERATION_ABORTED` which it didn't cancel could be issued again, from whichever thread is
running, instead of being reported as an error.
