-- SPDX-FileCopyrightText: 2026 Mika Tammi
-- SPDX-License-Identifier: MIT
{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}

-- | The check of hello-fpga-nixos-logo that needs no Microchip software:
-- the core, simulated clock by clock with short waits and a large angle
-- step, writes frames into an ILI9488 that only exists here, made of what
-- it puts on the bus.
--
--   * The bus follows the ILI9488's DBI Type B write timing, even with the
--     oscillator 1 % fast, and the commands are the expected ones.
--   * Every frame takes the same number of clocks, which gives the frame
--     rate.
--   * LED1 lights between the clear and the first frame, and LED2 stays
--     dark: stepped through the loop alone, the sequencer toggles it every
--     64 frames.
--   * Every frame equals, bit for bit, the renderer's functions applied to
--     the edge, gradient and column functions evaluated directly at every
--     pixel: no stepping, rows or pipeline. The rest of the screen stays
--     white.
--   * At every angle, the rotation unit's arithmetic gives the exactly
--     turned gradients, rounded, and the renderer's values fit their types
--     in the whole window.
--   * As the panel shows them, the frames match rsvg-convert's renderings of
--     the SVG turned by the same angles, except for a few pixels on the
--     edges, which the two sample differently.
--
-- Usage: frame-test STEP OUTPUT REFERENCE.ppm... The core turns the logo by
-- STEP/1024 of a turn a frame; there is one reference for each frame to
-- check. It writes each frame as the panel shows it, OUTPUT/frame-N.ppm,
-- and with the pixels that differ from the reference in magenta,
-- OUTPUT/diff-N.ppm.
module Main (main) where

import Clash.Prelude (Bit, BitVector, sampleN, toList)
import qualified Clash.Prelude as C
import Control.Monad (forM, unless, when)
import Data.Array.IO (IOUArray, newArray, writeArray)
import Data.Array.MArray (freeze)
import Data.Array.Unboxed (UArray, listArray, (!))
import Data.Bits (shiftL, shiftR, (.&.), (.|.))
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as BC
import Data.List (intercalate)
import Data.Word (Word16, Word8)
import Geometry
import NixosLogo
import System.Environment (getArgs)
import System.Exit (exitFailure)
import System.IO (hPutStrLn, stderr)
import Text.Printf (printf)

-- | Short waits, all different, so that the checks can tell them apart,
-- and the given angle step.
short :: Angle -> Config
short step' = Config {resetPulse = 3, resetWait = 5, sleepOutWait = 7, angleStep = step'}

-- | The longest a clock cycle may be shorter than 20 ns: the on-chip
-- oscillator is about 1 % accurate.
nsPerCycle :: Double
nsPerCycle = 19.8

-- | The pixels of a frame that may differ from rsvg-convert's rendering,
-- all of them on edges. Against an exact rendering, at most 41 do at any
-- angle.
edgeBudget :: Int
edgeBudget = 48

-- | Clocks a frame may take besides its pixels: the rotation unit, priming
-- the renderer, Memory Write and the loop.
frameOverhead :: Int
frameOverhead = 200

width, height, window, windowLeft :: Int
width = C.natToNum @Width
height = C.natToNum @Height
window = C.natToNum @Window
windowLeft = C.natToNum @WindowLeft

-- | A byte the panel took, on the rising edge of WR.
data Write = Write
  { writeFall :: !Int,
    writeRise :: !Int,
    writeData :: !Bit,
    writeByte :: !Word8
  }

data Bus = Bus
  { busCycle :: !Int,
    busPrevious :: !Lcd,
    busFall :: !Int,
    busRise :: !Int,
    busResetHigh :: !(Maybe Int),
    busFirstFall :: !(Maybe Int),
    -- | The rise of Sleep Out, and the fall of the write after it
    busSleepOut :: !(Maybe Int),
    busAfterSleepOut :: !(Maybe Int),
    -- | When LED1 and LED2 changed, and to what, in reverse
    busLed1 :: ![(Int, Bit)],
    busLed2 :: ![(Int, Bit)],
    busErrors :: ![String]
  }

-- | Follow the bus one clock, checking it against the ILI9488's timing.
watch :: Bus -> Lcd -> (Bus, Maybe Write)
watch bus lcd = (bus' {busCycle = n + 1, busPrevious = lcd}, written)
  where
    n = busCycle bus
    prev = busPrevious bus
    falls = lcdWrite prev == 1 && lcdWrite lcd == 0
    rises = lcdWrite prev == 0 && lcdWrite lcd == 1
    changed = (lcdData prev, lcdBus prev) /= (lcdData lcd, lcdBus lcd)
    ns cycles = fromIntegral cycles * nsPerCycle
    errors =
      [ "D/CX or the bus changed while WR was low or rising"
      | changed && not (lcdWrite prev == 1 && lcdWrite lcd == 1)
      ]
        <> ["RD went low" | lcdRead lcd == 0]
        <> ["WR high for under 15 ns" | falls && ns (n - busRise bus) < 15]
        <> ["WR low for under 15 ns" | rises && ns (n - busFall bus) < 15]
        <> ["write cycle under 40 ns" | rises && ns (n - busRise bus) < 40]
        <> ["write with CS high" | rises && lcdSelect lcd == 1]
        <> ["write during reset" | rises && lcdReset lcd == 0]
    written
      | rises = Just (Write (busFall bus) n (lcdData lcd) (fromIntegral (lcdBus lcd)))
      | otherwise = Nothing
    isSleepOut = maybe False (\w -> (writeData w, writeByte w) == (0, 0x11)) written
    bus' =
      bus
        { busFall = if falls then n else busFall bus,
          busRise = if rises then n else busRise bus,
          busResetHigh = case busResetHigh bus of
            Nothing | lcdReset lcd == 1 -> Just n
            r -> r,
          busFirstFall = case (busFirstFall bus, written) of
            (Nothing, Just w) -> Just (writeFall w)
            (f, _) -> f,
          busSleepOut = if isSleepOut then Just n else busSleepOut bus,
          busAfterSleepOut = case (busSleepOut bus, busAfterSleepOut bus, written) of
            (Just _, Nothing, Just w) -> Just (writeFall w)
            (_, a, _) -> a,
          busLed1 = [(n, led1 lcd) | led1 lcd /= led1 prev] <> busLed1 bus,
          busLed2 = [(n, led2 lcd) | led2 lcd /= led2 prev] <> busLed2 bus,
          busErrors = map (("cycle " <> show n <> ": ") <>) errors <> busErrors bus
        }

-- | The panel: the command it is taking, its window and where the next
-- pixel goes. Its memory is a separate array of RGB 5-6-5 words.
data Panel = Panel
  { panelCommand :: !(Maybe Word8),
    -- | Parameters of the command, in reverse
    panelParameters :: ![Word8],
    panelPixelBytes :: !Int,
    panelFirstByte :: !(Maybe Word8),
    panelColumns :: !(Int, Int),
    panelPages :: !(Int, Int),
    panelCursor :: !(Int, Int),
    -- | Commands done, with their parameters and pixel bytes, in reverse
    panelLog :: ![(Word8, [Word8], Int)],
    -- | Memory Writes: when they came, and the memory then, in reverse
    panelFrames :: ![(Int, UArray Int Word16)],
    panelErrors :: ![String]
  }

-- | Take a byte, as the ILI9488 does in 16 bits per pixel.
takeByte :: IOUArray Int Word16 -> Panel -> Write -> IO Panel
takeByte memory panel w
  | writeData w == 0 = do
      let done = case panelCommand panel of
            Just c -> (c, reverse (panelParameters panel), panelPixelBytes panel) : panelLog panel
            Nothing -> panelLog panel
          started = panel {panelCommand = Just (writeByte w), panelParameters = [], panelPixelBytes = 0, panelFirstByte = Nothing, panelLog = done}
      if writeByte w == 0x2C
        then do
          snapshot <- freeze memory
          pure started {panelCursor = (fst (panelColumns panel), fst (panelPages panel)), panelFrames = (writeRise w, snapshot) : panelFrames panel}
        else pure started
  | panelCommand panel == Just 0x2C = case panelFirstByte panel of
      Nothing -> pure panel {panelFirstByte = Just (writeByte w), panelPixelBytes = panelPixelBytes panel + 1}
      Just first -> do
        let (x, y) = panelCursor panel
            (left, right) = panelColumns panel
            (top, bottom) = panelPages panel
            cursor
              | x < right = (x + 1, y)
              | y < bottom = (left, y + 1)
              | otherwise = (left, top)
            word = fromIntegral first `shiftL` 8 .|. fromIntegral (writeByte w)
        if x < width && y < height
          then writeArray memory (y * width + x) word
          else pure ()
        pure
          panel
            { panelFirstByte = Nothing,
              panelPixelBytes = panelPixelBytes panel + 1,
              panelCursor = cursor,
              panelErrors = ["pixel off the screen" | x >= width || y >= height] <> panelErrors panel
            }
  | otherwise = do
      let parameters = writeByte w : panelParameters panel
          range = case reverse parameters of
            [a, b, c, d] -> Just (word16 a b, word16 c d)
            _ -> Nothing
          word16 a b = fromIntegral a `shiftL` 8 .|. fromIntegral b
      pure
        panel
          { panelParameters = parameters,
            panelColumns = if panelCommand panel == Just 0x2A then maybe (panelColumns panel) id range else panelColumns panel,
            panelPages = if panelCommand panel == Just 0x2B then maybe (panelPages panel) id range else panelPages panel
          }

-- | Commands and their parameters up to the given number of frames, with
-- the bytes of pixels they take.
expected :: Int -> [(Word8, [Word8], Int)]
expected frames =
  [ (0x36, [0x28], 0),
    (0x3A, [0x55], 0),
    (0x11, [], 0),
    (0x2A, bytes 0 <> bytes (width - 1), 0),
    (0x2B, bytes 0 <> bytes (height - 1), 0),
    (0x2C, [], 2 * width * height),
    (0x29, [], 0),
    (0x2A, bytes windowLeft <> bytes (windowLeft + window - 1), 0),
    (0x2B, bytes 0 <> bytes (window - 1), 0)
  ]
    <> replicate frames (0x2C, [], 2 * window * window)
  where
    bytes :: Int -> [Word8]
    bytes v = [fromIntegral (v `shiftR` 8), fromIntegral v]

-- | The window's pixel (i, j) at an angle as the renderer works it out,
-- with its functions evaluated directly in Integer.
model :: Angle -> Int -> Int -> Word16
model a = \i j ->
  let at :: (Bounded t, Integral t) => String -> Stepped -> t
      at what f = exact what (valueAt f i j)
      es = C.map (C.map (at "edge")) edgeSteps
      ts = C.map (at "fill") fillSteps
      v = at "column" columnSteps
      found = foldl (\f k -> choose k (insideLambda k v (es C.!! k)) (ts C.!! k) f) Nothing [minBound .. maxBound]
   in word (finish (products (segmentOf found)))
  where
    edgeSteps = C.map (C.map (rotated a)) edges
    fillSteps = C.map (rotated a . fillFunction) fills
    columnSteps = rotated a columnFunction

-- | A function's value at the window's pixel (i, j), from its steps.
valueAt :: Stepped -> Int -> Int -> Integer
valueAt f i j = toInteger (startValue f) + toInteger i * along + toInteger j * down f
  where
    along = toInteger (alongRow f)

-- | The step down a column, from the step to the next row.
down :: Stepped -> Integer
down f = toInteger (toNextRow f) + toInteger (window - 1) * toInteger (alongRow f)

-- | An Integer in a narrower type, which must hold it.
exact :: (Bounded a, Integral a) => String -> Integer -> a
exact what v
  | fits r v = r
  | otherwise = error (what <> " value " <> show v <> " out of range")
  where
    r = fromInteger v

fits :: (Bounded a, Integral a) => a -> Integer -> Bool
fits r v = v >= toInteger (minBound `asTypeOf` r) && v <= toInteger (maxBound `asTypeOf` r)

word :: C.Vec 2 (BitVector 8) -> Word16
word bytes = fromIntegral (C.pack bytes)

-- | At every angle, the steps are the exactly turned gradient, rounded
-- (half a unit, and a little more for the rounding of the sine and
-- cosine), the start and the step to the next row follow from them, and
-- everything the renderer keeps fits its type in the window and one row
-- past it, the steps along a row theirs.
checkAngles :: [String]
checkAngles =
  [ problem
  | a <- [minBound .. maxBound :: Angle],
    let radians = 2 * pi * fromIntegral a / fromIntegral (C.natToNum @Angles :: Int) :: Double,
    (name, function, inRange, alongInRange) <-
      [ ("edge " <> show j <> " of lambda " <> show k, e, fits (0 :: EdgeValue), fits (0 :: EdgeStep))
      | (k, lambda) <- zip [0 :: Int ..] (toList edges),
        (j, e) <- zip [0 :: Int ..] (toList lambda)
      ]
        <> [("fill " <> show k, fillFunction f, fits (0 :: FillValue), fits (0 :: FillStep)) | (k, f) <- zip [0 :: Int ..] (toList fills)]
        <> [("column", columnFunction, fits (0 :: ColumnValue), fits (0 :: ColumnStep))],
    let f = rotated a function
        gx = fromIntegral (gradientX function) / 2 ^ gradientExtra
        gy = fromIntegral (gradientY function) / 2 ^ gradientExtra
        along = toInteger (alongRow f)
        down' = down f
        lastPixel = toInteger (window - 1)
        kept =
          [toInteger (startValue f), toInteger (toNextRow f)]
            <> [valueAt f i j | i <- [0, window - 1], j <- [0, window]],
    problem <-
      [ name <> " at angle " <> show a <> ": " <> what
      | (what, bad) <-
          [ ("step along a row", abs (fromInteger along - (gx * cos radians - gy * sin radians)) > 0.6),
            ("step down a column", abs (fromInteger down' - (gx * sin radians + gy * cos radians)) > 0.6),
            ("start", toInteger (startValue f) /= toInteger (atCentre function) - (lastPixel * (along + down') + 1) `shiftR` 1),
            ("out of range", not (all inRange kept && alongInRange along))
          ],
        bad
      ]
  ]

-- | LED2 toggles every 64 frames: entering the program's loop step over
-- and over, the sequencer toggles it after the 64th time and the 128th.
checkLed2 :: [String]
checkLed2 =
  [ "LED2 " <> show (led2 (out s)) <> " after " <> show k <> " frames"
  | (k, s) <- zip [0 :: Int ..] (take 130 (iterate (enter config prog white loop) initial)),
    led2 (out s) /= if even (k `div` 64) then 1 else 0
  ]
  where
    config = short 1
    prog = program config
    loop = case C.findIndex isLoop prog of
      Just i -> i
      Nothing -> error "no Loop in the program"
    isLoop Loop = True
    isLoop _ = False

-- | A colour as the panel's RGB 5-6-5, each channel rounded.
rgb565 :: Word8 -> Word8 -> Word8 -> Word16
rgb565 r g b = level 31 r `shiftL` 11 .|. level 63 g `shiftL` 5 .|. level 31 b
  where
    -- 255 is odd, so c * levels / 255 is never halfway between two levels.
    level levels c = fromIntegral ((fromIntegral c * levels + 127) `div` 255 :: Int)

-- | The channels of an RGB 5-6-5 word.
channels :: Word16 -> [Int]
channels w = [fromIntegral (w `shiftR` 11), fromIntegral (w `shiftR` 5 .&. 63), fromIntegral (w .&. 31)]

-- | What the panel shows of a word, widened to 8 bits a channel.
shown :: Word16 -> [Word8]
shown w = zipWith widen [5, 6, 5] (channels w)
  where
    widen :: Int -> Int -> Word8
    widen bits c = fromIntegral ((c `shiftL` (8 - bits)) .|. (c `shiftR` (2 * bits - 8)))

readPpm :: FilePath -> IO B.ByteString
readPpm path = do
  bytes <- B.readFile path
  case header (4 :: Int) [] bytes of
    (["P6", w, h, "255"], rest)
      | read w == width && read h == height && B.length rest >= 3 * width * height ->
          pure (B.take (3 * width * height) rest)
    _ -> fail (path <> ": not a " <> show width <> "x" <> show height <> " PPM")
  where
    header 0 tokens rest = (reverse tokens, B.drop 1 rest)
    header k tokens s =
      let s' = BC.dropWhile isSpace s
       in case BC.uncons s' of
            Just ('#', _) -> header k tokens (BC.dropWhile (/= '\n') s')
            _ ->
              let (token, rest) = BC.break isSpace s'
               in header (k - 1) (BC.unpack token : tokens) rest
    isSpace = (`elem` (" \t\r\n" :: String))

writePpm :: FilePath -> [Word8] -> IO ()
writePpm path pixels =
  B.writeFile path (BC.pack ("P6\n" <> show width <> " " <> show height <> "\n255\n") <> B.pack pixels)

-- | Compare a frame with the reference as the panel would show it: in RGB
-- 5-6-5, where colours one step apart in a channel are the same. A pixel
-- that differs is on an edge when one of its neighbours in the reference
-- has another colour, which the frame shows instead. Writes the frame and
-- the difference; returns the pixels on edges and elsewhere that differ.
compareFrame :: FilePath -> FilePath -> UArray Int Word16 -> B.ByteString -> IO (Int, [(Int, Int)])
compareFrame framePath diffPath frame reference = do
  let references :: UArray Int Word16
      references =
        listArray
          (0, width * height - 1)
          [rgb565 (B.index reference (3 * i)) (B.index reference (3 * i + 1)) (B.index reference (3 * i + 2)) | i <- [0 .. width * height - 1]]
      ref x y = channels (references ! (y * width + x))
      ours x y = channels (frame ! (y * width + x))
      steps a b = maximum (zipWith (\p q -> abs (p - q)) a b)
      neighbours x y =
        [ref x' y' | dy <- [-1, 0, 1], dx <- [-1, 0, 1], (dx, dy) /= (0, 0), let x' = x + dx, let y' = y + dy, x' >= 0, x' < width, y' >= 0, y' < height]
      verdict x y
        | steps (ours x y) (ref x y) <= 1 = Nothing
        | any (\n -> steps n (ref x y) > 2 && steps n (ours x y) <= 1) (neighbours x y) = Just True
        | otherwise = Just False
      verdicts = [((x, y), v) | y <- [0 .. height - 1], x <- [0 .. width - 1], Just v <- [verdict x y]]
      panel = [c | i <- [0 .. width * height - 1], c <- shown (frame ! i)]
      diff =
        [ c
        | y <- [0 .. height - 1],
          x <- [0 .. width - 1],
          c <- case verdict x y of
            Nothing -> map (\v -> 255 - (255 - v) `div` 4) (shown (frame ! (y * width + x)))
            Just _ -> [255, 0, 255]
        ]
  writePpm framePath panel
  writePpm diffPath diff
  pure (length (filter snd verdicts), [p | (p, False) <- verdicts])

main :: IO ()
main = do
  stepArg : output : referencePaths <- getArgs
  let failWith message = hPutStrLn stderr ("frame-test: " <> message) >> exitFailure
      frames = length referencePaths
      step' = fromInteger (read stepArg) :: Angle
      config = short step'
      cycleLimit = 6 * (width * height + (frames + 1) * window * window) + 10_000

  -- The real waits, with the oscillator 1 % fast.
  let ms cycles = fromIntegral cycles * nsPerCycle / 1e6 :: Double
  unless (ms (resetPulse hardware) >= 0.01) (failWith "RESX low for under 10 us")
  unless (ms (resetWait hardware) >= 120) (failWith "Sleep Out within 120 ms of the reset")
  unless (ms (sleepOutWait hardware) >= 120) (failWith "a command within 120 ms of Sleep Out")

  -- The steps at every angle, and LED2's period.
  case checkAngles <> checkLed2 of
    [] -> pure ()
    problems -> failWith (unlines (take 10 problems))

  -- Simulate until the frames are in the panel's memory: the clear, then
  -- each frame, ends with the next Memory Write.
  memory <- newArray (0, width * height - 1) 0 :: IO (IOUArray Int Word16)
  let never = -1_000_000
      bus0 = Bus 0 (out initial) never never Nothing Nothing Nothing Nothing [] [] []
      panel0 = Panel Nothing [] 0 Nothing (0, width - 1) (0, height - 1) (0, 0) [] [] []
      run !bus !panel (lcd : rest)
        | null (busErrors bus) && null (panelErrors panel) && length (panelFrames panel) < frames + 2 && busCycle bus < cycleLimit = do
            let (bus', written) = watch bus lcd
            panel' <- maybe (pure panel) (takeByte memory panel) written
            run bus' panel' rest
      run bus panel _ = pure (bus, panel)
  (bus, panel) <- run bus0 panel0 (sampleN @Dom50 cycleLimit (core config))
  unless (null (busErrors bus)) (failWith (unlines (take 10 (reverse (busErrors bus)))))
  unless (null (panelErrors panel)) (failWith (unlines (take 10 (reverse (panelErrors panel)))))
  unless (length (panelFrames panel) == frames + 2) (failWith (show frames <> " frames not within " <> show cycleLimit <> " clocks"))

  -- The waits, short here.
  case (busResetHigh bus, busFirstFall bus) of
    (Just high, Just first) | high >= fromIntegral (resetPulse config) && first - high >= fromIntegral (resetWait config) -> pure ()
    _ -> failWith "the reset is too short or the first command too early"
  case (busSleepOut bus, busAfterSleepOut bus) of
    (Just sleepOut, Just after) | after - sleepOut >= fromIntegral (sleepOutWait config) -> pure ()
    _ -> failWith "a command too soon after Sleep Out"

  -- The commands, and the pixels they took.
  let commands = reverse (panelLog panel)
  unless (commands == expected frames) (failWith ("unexpected commands: " <> show (take 20 commands)))

  -- Every frame takes as long as the next.
  let snapshots = reverse (panelFrames panel)
      starts = map fst (drop 1 snapshots)
      periods = zipWith (-) (drop 1 starts) starts
  period <- case periods of
    p : _ | all (== p) periods -> pure p
    _ -> failWith ("frames of different lengths: " <> show periods) >> pure 0
  when (period > 6 * window * window + frameOverhead) (failWith ("frames of " <> show period <> " clocks"))

  -- LED1 lights once, after the clear's Memory Write and before the first
  -- frame's, and LED2 doesn't change in the frames simulated.
  let clearStart = fst (snapshots !! 0)
      firstFrame = fst (snapshots !! 1)
  case reverse (busLed1 bus) of
    [(c, 0)] | c > clearStart && c < firstFrame -> pure ()
    changes -> failWith ("LED1 changed " <> show changes <> ", not once to lit between cycles " <> show clearStart <> " and " <> show firstFrame)
  unless (null (busLed2 bus)) (failWith ("LED2 changed " <> show (reverse (busLed2 bus))))

  -- The clear, and the frames bit for bit against the model, with the rest
  -- of the screen white.
  let cleared = snd (snapshots !! 1)
  unless (all (\i -> cleared ! i == 0xFFFF) [0 .. width * height - 1]) (failWith "the screen is not white after the clear")
  results <- forM (zip3 [0 :: Int ..] (map snd (drop 2 snapshots)) referencePaths) $ \(k, frame, referencePath) -> do
    let a = fromIntegral k * step'
        pixel = model a
        expectedAt x y
          | x >= windowLeft && x < windowLeft + window && y < window = pixel (x - windowLeft) y
          | otherwise = 0xFFFF
        mismatches = [(x, y) | y <- [0 .. height - 1], x <- [0 .. width - 1], frame ! (y * width + x) /= expectedAt x y]
    case mismatches of
      [] -> pure ()
      (x, y) : _ ->
        failWith
          ( "frame "
              <> show k
              <> ": "
              <> show (length mismatches)
              <> " pixels differ from the model, first ("
              <> show x
              <> ", "
              <> show y
              <> "): "
              <> show (frame ! (y * width + x))
              <> " instead of "
              <> show (expectedAt x y)
          )

    -- Against the SVG: only edge pixels may differ, and only a few.
    reference <- readPpm referencePath
    (onEdges, elsewhere) <- compareFrame (output <> "/frame-" <> show k <> ".ppm") (output <> "/diff-" <> show k <> ".ppm") frame reference
    unless (null elsewhere) (failWith ("frame " <> show k <> ": " <> show (length elsewhere) <> " pixels off the edges differ from the SVG, e.g. " <> show (take 5 elsewhere)))
    when (onEdges > edgeBudget) (failWith ("frame " <> show k <> ": " <> show onEdges <> " edge pixels differ from the SVG, more than " <> show edgeBudget))
    pure (a, onEdges)

  printf
    "frame-test: %d clocks a frame, %.2f frames a second at 50 MHz; every frame equals the model; edge pixels that differ from the SVG, by angle in 1/%d of a turn: %s\n"
    period
    (50e6 / fromIntegral period :: Double)
    (C.natToNum @Angles :: Int)
    (intercalate ", " [show a <> ": " <> show n | (a, n) <- results])
