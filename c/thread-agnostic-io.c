#include <winsock2.h>
#include <windows.h>
#include <stdio.h>

static void pair(SOCKET *c, SOCKET *s) {
  SOCKET l = WSASocketW(AF_INET, SOCK_STREAM, 0, NULL, 0, WSA_FLAG_OVERLAPPED);
  struct sockaddr_in a = {0}; int n = sizeof a;
  a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  bind(l, (struct sockaddr *)&a, sizeof a); listen(l, 1); getsockname(l, (struct sockaddr *)&a, &n);
  *c = WSASocketW(AF_INET, SOCK_STREAM, 0, NULL, 0, WSA_FLAG_OVERLAPPED);
  connect(*c, (struct sockaddr *)&a, sizeof a);
  *s = accept(l, NULL, NULL); closesocket(l);
}

typedef struct { SOCKET s; OVERLAPPED *ov; char buf[16]; WSABUF wb; DWORD tid; } Req;

static void issue(Req *r) {
  DWORD flags = 0; r->wb.buf = r->buf; r->wb.len = sizeof r->buf; r->tid = GetCurrentThreadId();
  int ret = WSARecv(r->s, &r->wb, 1, NULL, &flags, r->ov, NULL);
  printf("  issued recv sock=%llu tid=%lu ret=%d err=%d\n", (unsigned long long)r->s, r->tid, ret, WSAGetLastError());
}
static DWORD WINAPI issuer(LPVOID p) { issue((Req *)p); return 0; }

static void issueOnExitingThread(Req *r) {
  HANDLE t = CreateThread(NULL, 0, issuer, r, 0, NULL);
  WaitForSingleObject(t, INFINITE); CloseHandle(t);
  printf("  issuing thread exited\n");
}

int main(void) {
  WSADATA w; WSAStartup(MAKEWORD(2, 2), &w);
  printf("pid=%lu\n", GetCurrentProcessId());
  HANDLE iocp = CreateIoCompletionPort(INVALID_HANDLE_VALUE, NULL, 0, 0);
  DWORD bytes; ULONG_PTR key; OVERLAPPED *got; SOCKET c, s;

  printf("A: IOCP socket, CancelIoEx from main\n");
  { OVERLAPPED ov = {0}; Req r = {0}; pair(&c, &s); r.s = s; r.ov = &ov;
    CreateIoCompletionPort((HANDLE)s, iocp, 1, 0); issue(&r); Sleep(50);
    printf("  CancelIoEx=%d\n", CancelIoEx((HANDLE)s, &ov));
    BOOL ok = GetQueuedCompletionStatus(iocp, &bytes, &key, &got, 2000);
    printf("  completion ok=%d err=%lu internal=0x%llx\n", ok, ok ? 0 : GetLastError(), (unsigned long long)ov.Internal);
    closesocket(c); closesocket(s); }

  printf("B: socket without IOCP, issuing thread exits\n");
  { OVERLAPPED ov = {0}; Req r = {0}; pair(&c, &s); r.s = s; r.ov = &ov; ov.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
    issueOnExitingThread(&r); DWORD wr = WaitForSingleObject(ov.hEvent, 2000);
    printf("  wait=%lu internal=0x%llx\n", wr, (unsigned long long)ov.Internal);
    closesocket(c); closesocket(s); }

  printf("C: IOCP socket, issuing thread exits\n");
  { OVERLAPPED ov = {0}; Req r = {0}; pair(&c, &s); r.s = s; r.ov = &ov;
    CreateIoCompletionPort((HANDLE)s, iocp, 2, 0); issueOnExitingThread(&r); Sleep(50); send(c, "x", 1, 0);
    BOOL ok = GetQueuedCompletionStatus(iocp, &bytes, &key, &got, 2000);
    printf("  completion ok=%d err=%lu bytes=%lu internal=0x%llx\n", ok, ok ? 0 : GetLastError(), bytes, (unsigned long long)ov.Internal);
    closesocket(c); closesocket(s); }
  for (int inherit = 1; inherit >= 0; inherit--) {
    printf("%s: IOCP socket, %sinheritable, child process exits, then issuing thread exits\n", inherit ? "D" : "E", inherit ? "" : "non-");
    OVERLAPPED ov = {0}; Req r = {0}; pair(&c, &s); r.s = s; r.ov = &ov;
    CreateIoCompletionPort((HANDLE)s, iocp, 3, 0);
    SetHandleInformation((HANDLE)s, HANDLE_FLAG_INHERIT, inherit ? HANDLE_FLAG_INHERIT : 0);
    STARTUPINFOW si = {sizeof si}; PROCESS_INFORMATION pi; wchar_t cmd[] = L"cmd.exe /c exit";
    CreateProcessW(NULL, cmd, NULL, NULL, TRUE, CREATE_NO_WINDOW, NULL, NULL, &si, &pi);
    WaitForSingleObject(pi.hProcess, INFINITE); CloseHandle(pi.hProcess); CloseHandle(pi.hThread);
    printf("  child exited\n");
    issueOnExitingThread(&r); Sleep(50); send(c, "x", 1, 0);
    BOOL ok = GetQueuedCompletionStatus(iocp, &bytes, &key, &got, 2000);
    printf("  completion ok=%d err=%lu bytes=%lu internal=0x%llx\n", ok, ok ? 0 : GetLastError(), bytes, (unsigned long long)ov.Internal);
    closesocket(c); closesocket(s);
  }
  return 0;
}
