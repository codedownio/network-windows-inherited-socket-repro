import Control.Concurrent
import Control.Exception (SomeException, try)
import Control.Monad
import qualified Data.ByteString.Char8 as BC
import Data.Word (Word32)
import Foreign.Ptr (Ptr, nullPtr)
import Network.Socket
import Network.Socket.ByteString (recv, sendAll)
import System.Environment (getArgs)
import System.Process
import System.Timeout (timeout)

foreign import ccall safe "Sleep" c_Sleep :: Word32 -> IO ()
foreign import ccall unsafe "GetCurrentThreadId" c_GetCurrentThreadId :: IO Word32
foreign import ccall unsafe "OpenThread" c_OpenThread :: Word32 -> Bool -> Word32 -> IO (Ptr ())
foreign import ccall unsafe "WaitForSingleObject" c_WaitForSingleObject :: Ptr () -> Word32 -> IO Word32
foreign import ccall unsafe "CloseHandle" c_CloseHandle :: Ptr () -> IO Bool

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

-- | A connected pair of TCP sockets over loopback: the one 'connect'ed, and the one 'accept'ed
connectedPair :: IO (Socket, Socket)
connectedPair = do
  listener <- socket AF_INET Stream defaultProtocol
  bind listener (SockAddrInet 0 (tupleToHostAddress (127, 0, 0, 1)))
  listen listener 1
  port <- socketPort listener
  connected <- socket AF_INET Stream defaultProtocol
  connect connected (SockAddrInet port (tupleToHostAddress (127, 0, 0, 1)))
  (accepted, _) <- accept listener
  close listener
  return (connected, accepted)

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

data Outcome = Received | SpuriousEof | Failed String | TimedOut deriving (Eq, Show)

data Side = Connected | Accepted deriving (Eq, Show)

-- | Optionally let a child process inherit the sockets and exit, then start a recv with nothing to
-- read, churn worker threads so the recv's issuing OS thread is likely retired, then send a byte
-- and see what the recv returned
trial :: Bool -> Side -> Int -> IO (Bool, Outcome)
trial child side workers = do
  (connected, accepted) <- connectedPair
  let (receiver, sender) = case side of { Connected -> (connected, accepted); Accepted -> (accepted, connected) }
  when child runChild
  issuer <- newEmptyMVar
  result <- newEmptyMVar
  _ <- forkIO $ do
    c_GetCurrentThreadId >>= putMVar issuer
    try (recv receiver 16) >>= putMVar result
  tid <- takeMVar issuer
  threadDelay 20000
  churnWorkers workers
  exited <- hasExited tid
  sendAll sender (BC.pack "x")
  r <- timeout 2000000 (takeMVar result)
  close connected
  close accepted
  return (exited, outcome r)
  where
    outcome :: Maybe (Either SomeException BC.ByteString) -> Outcome
    outcome Nothing = TimedOut
    outcome (Just (Left e)) = Failed (show e)
    outcome (Just (Right bs)) | BC.null bs = SpuriousEof
                              | otherwise = Received

main :: IO ()
main = do
  args <- getArgs
  let trials = case args of { (t : _) -> read t; [] -> 50 }
      workers = case args of { (_ : w : _) -> read w; _ -> 16 }
  forM_ [(child, side) | child <- [True, False], side <- [Connected, Accepted]] $ \(child, side) -> do
    results <- replicateM trials (trial child side workers)
    let count p = length (filter p results)
        exitedWith o = count (\(e, r) -> e && r == o)
    putStrLn $ "recv on the " ++ show side ++ " socket, "
      ++ (case child of { True -> "after a child process that inherited it exited"; False -> "no child process" })
      ++ ": " ++ show trials ++ " trials, issuing OS thread exited in " ++ show (count fst)
    forM_ [Received, SpuriousEof, TimedOut] $ \o ->
      putStrLn $ "  " ++ show o ++ ": " ++ show (count ((== o) . snd))
        ++ " (issuing thread exited in " ++ show (exitedWith o) ++ ")"
    forM_ [r | (_, r@(Failed _)) <- results] $ \r -> putStrLn ("  " ++ show r)
