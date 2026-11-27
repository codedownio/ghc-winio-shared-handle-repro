import Control.Concurrent
import Control.Exception (SomeException, try)
import Control.Monad
import qualified Data.ByteString.Char8 as BC
import Data.IORef
import Data.Word (Word32)
import Foreign.C.String (CWString, withCWString)
import Foreign.Marshal.Alloc (alloca)
import Foreign.Ptr (Ptr, nullPtr, castPtr)
import System.Environment (getArgs)
import System.IO
import System.Process
import System.Timeout (timeout)
import System.Win32.Types (HANDLE, withHandleToHANDLE)

foreign import ccall safe "Sleep" c_Sleep :: Word32 -> IO ()
foreign import ccall unsafe "GetCurrentThreadId" c_GetCurrentThreadId :: IO Word32
foreign import ccall unsafe "OpenThread" c_OpenThread :: Word32 -> Bool -> Word32 -> IO HANDLE
foreign import ccall unsafe "WaitForSingleObject" c_WaitForSingleObject :: HANDLE -> Word32 -> IO Word32
foreign import ccall unsafe "CloseHandle" c_CloseHandle :: HANDLE -> IO Bool
foreign import ccall unsafe "SetHandleInformation" c_SetHandleInformation :: HANDLE -> Word32 -> Word32 -> IO Bool
foreign import ccall unsafe "CreateNamedPipeW"
  c_CreateNamedPipe :: CWString -> Word32 -> Word32 -> Word32 -> Word32 -> Word32 -> Word32 -> Ptr () -> IO HANDLE
foreign import ccall safe "ConnectNamedPipe" c_ConnectNamedPipe :: HANDLE -> Ptr () -> IO Bool
foreign import ccall safe "WriteFile" c_WriteFile :: HANDLE -> Ptr () -> Word32 -> Ptr Word32 -> Ptr () -> IO Bool

-- | Whether the OS thread with this id has exited
hasExited :: Word32 -> IO Bool
hasExited tid = do
  h <- c_OpenThread 0x00100000 False tid -- SYNCHRONIZE
  case h == nullPtr of
    True -> return True
    False -> do
      r <- c_WaitForSingleObject h 0
      _ <- c_CloseHandle h
      return (r == 0)

-- | A named pipe: its server end as a plain HANDLE to write with, and its client end opened with
-- 'openFile', so it's an ordinary 'Handle' served by the native I/O manager
pipePair :: IORef Int -> IO (HANDLE, Handle)
pipePair counter = do
  n <- atomicModifyIORef' counter (\i -> (i + 1, i))
  let name = "\\\\.\\pipe\\ghc-winio-shared-handle-repro-" ++ show n
  server <- withCWString name $ \s ->
    -- PIPE_ACCESS_OUTBOUND, PIPE_TYPE_BYTE, one instance, 4K buffers
    c_CreateNamedPipe s 0x00000002 0 1 4096 4096 0 nullPtr
  client <- openFile name ReadMode
  _ <- c_ConnectNamedPipe server nullPtr
  return (server, client)

writeByte :: HANDLE -> IO ()
writeByte server = BC.useAsCStringLen (BC.pack "x") $ \(p, len) -> alloca $ \written ->
  void (c_WriteFile server (castPtr p) (fromIntegral len) written nullPtr)

-- | A child process which inherits whatever handles are inheritable, and exits at once
runChild :: IO ()
runChild = do
  (_, _, _, ph) <- createProcess (shell "exit")
  void (waitForProcess ph)

-- | Run many safe foreign calls at once, so the RTS starts a worker OS thread for each, and then
-- retires the spare ones as the calls return
churnWorkers :: Int -> IO ()
churnWorkers n = do
  dones <- replicateM n $ do
    done <- newEmptyMVar
    _ <- forkIO (c_Sleep 20 >> putMVar done ())
    return done
  mapM_ takeMVar dones
  threadDelay 50000

data Outcome = Received | Eof | Failed String | TimedOut deriving (Eq, Show)

-- | Optionally share the read end with a child process which exits, then start a read with nothing
-- to read, churn worker threads so the read's issuing OS thread is likely retired, then write a
-- byte and see what the read returned
trial :: IORef Int -> Bool -> Int -> IO (Bool, Outcome)
trial counter child workers = do
  (server, client) <- pipePair counter
  when child $ do
    _ <- withHandleToHANDLE client $ \h -> c_SetHandleInformation h 1 1 -- HANDLE_FLAG_INHERIT
    runChild
  issuer <- newEmptyMVar
  result <- newEmptyMVar
  _ <- forkIO $ do
    c_GetCurrentThreadId >>= putMVar issuer
    try (BC.hGetSome client 16) >>= putMVar result
  tid <- takeMVar issuer
  threadDelay 20000
  churnWorkers workers
  exited <- hasExited tid
  writeByte server
  r <- timeout 2000000 (takeMVar result)
  _ <- c_CloseHandle server
  hClose client
  return (exited, outcome r)
  where
    outcome :: Maybe (Either SomeException BC.ByteString) -> Outcome
    outcome Nothing = TimedOut
    outcome (Just (Left e)) = Failed (show e)
    outcome (Just (Right bs)) | BC.null bs = Eof
                              | otherwise = Received

main :: IO ()
main = do
  args <- getArgs
  let trials = case args of { (t : _) -> read t; [] -> 50 }
      workers = case args of { (_ : w : _) -> read w; _ -> 16 }
  counter <- newIORef 0
  forM_ [True, False] $ \child -> do
    results <- replicateM trials (trial counter child workers)
    let count p = length (filter p results)
        failed = [e | (_, Failed e) <- results]
    putStrLn $ "hGetSome on a pipe Handle, "
      ++ (case child of { True -> "after a child process that inherited it exited"; False -> "no child process" })
      ++ ": " ++ show trials ++ " trials, issuing OS thread exited in " ++ show (count fst)
    forM_ [Received, Eof, TimedOut] $ \o ->
      putStrLn $ "  " ++ show o ++ ": " ++ show (count ((== o) . snd))
        ++ " (issuing thread exited in " ++ show (count (\(e, r) -> e && r == o)) ++ ")"
    putStrLn $ "  Failed: " ++ show (length failed)
      ++ " (issuing thread exited in " ++ show (count (\(e, r) -> e && isFailed r)) ++ ")"
    forM_ (take 1 failed) $ \e -> putStrLn ("    e.g. " ++ e)
  where
    isFailed (Failed _) = True
    isFailed _ = False
