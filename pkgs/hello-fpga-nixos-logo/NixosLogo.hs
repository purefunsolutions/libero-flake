-- SPDX-FileCopyrightText: 2026 Mika Tammi
-- SPDX-License-Identifier: MIT
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE TypeOperators #-}
{-# LANGUAGE NoImplicitPrelude #-}
{-# LANGUAGE NoStarIsType #-}
{-# OPTIONS_GHC -fplugin GHC.TypeLits.Extra.Solver #-}
{-# OPTIONS_GHC -fplugin GHC.TypeLits.KnownNat.Solver #-}
{-# OPTIONS_GHC -fplugin GHC.TypeLits.Normalise #-}

-- | The NixOS rainbow snowflake turning on the Hello FPGA kit's LCD, a 3.5"
-- ILI9488 panel on an 8-bit MIPI DBI Type B bus, at as many frames a second
-- as the bus carries within the panel's timing: 81.
--
-- The logo is not stored as a picture: the renderer works it out pixel by
-- pixel, in the order the panel takes them. Each edge of the six lambdas is
-- a linear function of the pixel position, stepped by one addition per
-- pixel, and so are the lambdas' linear gradients and the logo's own
-- column. A pixel is inside a lambda when an odd number of its edges cross
-- the logo's column through the pixel above it (the even-odd rule of the
-- SVG). Turning the logo turns the functions' gradients, which a rotation
-- unit works out before each frame. @flake-geometry.py@ turns the official
-- SVG into the functions (the module @Geometry@).
--
-- A pixel takes six clocks on the bus, and the renderer takes one lambda a
-- clock: the lambdas' values of each function sit in a ring that turns
-- past a single adder, so eleven adders step the 61 functions: nine for the
-- edges, one for the gradients and one for the column.
--
-- After setting the panel up and clearing it, the design draws frame after
-- frame into the square the logo turns in, a step of the angle further
-- each time. LED1 lights when the frames start, and LED2 toggles every 64
-- frames.
--
-- @nixos_logo.v@ clocks this module from the SmartFusion 2's on-chip 50 MHz
-- oscillator and resets it at power-up and with SW1.
module NixosLogo where

import Clash.Explicit.Reset (orReset)
import Clash.Prelude
import Data.Maybe (isJust)
import Geometry

-- | The on-chip 25/50 MHz RC oscillator at 50 MHz. The reset is active
-- low: the power-on reset and SW1, synchronized. It is synchronous, so the
-- renderer can add its clear of the rings to it.
createDomain
  vSystem
    { vName = "Dom50",
      vPeriod = 20000,
      vResetKind = Synchronous,
      vResetPolarity = ActiveLow
    }

-- | The panel's bus and the debug LEDs, straight from registers: the
-- strobes are active low, and so are the LEDs.
data Lcd = Lcd
  { -- | RESX
    lcdReset :: Bit,
    -- | CSX
    lcdSelect :: Bit,
    -- | D/CX: 0 for commands, 1 for parameters and pixels
    lcdData :: Bit,
    -- | WRX: the panel takes the bus on its rising edge
    lcdWrite :: Bit,
    -- | RDX
    lcdRead :: Bit,
    lcdBus :: BitVector 8,
    led1 :: Bit,
    led2 :: Bit,
    led3 :: Bit
  }
  deriving (Generic, NFDataX, Eq, Show)

-- | An angle, in 1/Angles of a turn.
type Angle = Unsigned AngleBits

-- | The waits of the start-up sequence, in clock cycles, and the angle the
-- logo turns by from frame to frame.
data Config = Config
  { -- | RESX low
    resetPulse :: Unsigned 23,
    -- | From RESX high to the first command
    resetWait :: Unsigned 23,
    -- | From Sleep Out to the next command
    sleepOutWait :: Unsigned 23,
    angleStep :: Angle
  }

-- | 10 ms, 150 ms and 150 ms at 50 MHz. The ILI9488 needs 10 us, 120 ms and
-- 120 ms; the on-chip oscillator is only about 1 % accurate. One step a
-- frame: a turn in 1024 frames, 12.6 s.
hardware :: Config
hardware =
  Config
    { resetPulse = 500_000,
      resetWait = 7_500_000,
      sleepOutWait = 7_500_000,
      angleStep = 1
    }

-- | Memory Access Control: rows and columns exchanged for the landscape
-- panel, and its BGR colour filter. Microchip's demos for the kit mirror the
-- picture too (0x68 or 0xA8); seen on the kit, 0x28 is upright.
madctl :: BitVector 8
madctl = 0x28

-- | One step of the program.
data Op
  = SetReset Bit
  | -- | At least one cycle
    Wait (Unsigned 23)
  | Command (BitVector 8)
  | Parameter (BitVector 8)
  | -- | The whole screen white, after Memory Write
    Clear
  | -- | Set the renderer up for the frame's angle
    Turn
  | -- | The window's pixels, after Memory Write
    Pixels
  | -- | On to the next frame, at the next angle
    Loop

-- | The steps before the first frame.
type SetupLength = 33

type ProgramLength = SetupLength + 4

-- | Reset the panel and set it up, clear its memory, and only then turn the
-- display on, so the old memory never shows. Then frame after frame into
-- the window: Memory Write starts at the window's first pixel every time.
program :: Config -> Vec ProgramLength Op
program c =
  SetReset 0
    :> Wait (resetPulse c)
    :> SetReset 1
    :> Wait (resetWait c)
    :> Command 0x36 -- Memory Access Control
    :> Parameter madctl
    :> Command 0x3A -- Interface Pixel Format
    :> Parameter 0x55 -- 16 bits per pixel, RGB 5-6-5, as two bytes
    :> Command 0x11 -- Sleep Out
    :> Wait (sleepOutWait c)
    :> Command 0x2A -- Column Address Set: the screen
    :> Parameter 0
    :> Parameter 0
    :> Parameter (high (natToNum @(Width - 1)))
    :> Parameter (low (natToNum @(Width - 1)))
    :> Command 0x2B -- Page Address Set: the screen
    :> Parameter 0
    :> Parameter 0
    :> Parameter (high (natToNum @(Height - 1)))
    :> Parameter (low (natToNum @(Height - 1)))
    :> Command 0x2C -- Memory Write
    :> Clear
    :> Command 0x29 -- Display On
    :> Command 0x2A -- Column Address Set: the window
    :> Parameter (high (natToNum @WindowLeft))
    :> Parameter (low (natToNum @WindowLeft))
    :> Parameter (high (natToNum @(WindowLeft + Window - 1)))
    :> Parameter (low (natToNum @(WindowLeft + Window - 1)))
    :> Command 0x2B -- Page Address Set: the window
    :> Parameter 0
    :> Parameter 0
    :> Parameter (high (natToNum @(Window - 1)))
    :> Parameter (low (natToNum @(Window - 1)))
    -- frameStart
    :> Turn
    :> Command 0x2C -- Memory Write
    :> Pixels
    :> Loop
    :> Nil
  where
    high, low :: BitVector 16 -> BitVector 8
    high = fst . split
    low = snd . split

frameStart :: Index ProgramLength
frameStart = natToNum @SetupLength

-- | A colour as the panel's two bytes: RGB 5-6-5.
type Colour = Vec 2 (BitVector 8)

white :: Colour
white = repeat maxBound

-- | The sequencer's state. 'out' is the register driving the pins.
data State = State
  { pc :: Index ProgramLength,
    -- | Clock of the byte being written
    slot :: Index 3,
    -- | Clocks left of a wait, clocks left of priming the renderer, or
    -- pixels left of the screen or the window, this one included
    count :: Unsigned 23,
    -- | Byte of the pixel being written
    byteOfPixel :: Index 2,
    pixel :: Colour,
    -- | Tells the renderer to move on to the next pixel
    advance :: Bool,
    -- | Starts the rotation unit
    turn :: Bool,
    angle :: Angle,
    -- | Frames since LED2 last toggled
    frames :: Index 64,
    out :: Lcd
  }
  deriving (Generic, NFDataX)

-- | The panel in reset, selected, the strobes and the LEDs off.
initial :: State
initial =
  State
    { pc = 0,
      slot = 0,
      count = 0,
      byteOfPixel = 0,
      pixel = repeat 0,
      advance = False,
      turn = False,
      angle = 0,
      frames = 0,
      out =
        Lcd
          { lcdReset = 0,
            lcdSelect = 0,
            lcdData = 0,
            lcdWrite = 1,
            lcdRead = 1,
            lcdBus = 0,
            led1 = 1,
            led2 = 1,
            led3 = 1
          }
    }

-- | One clock of the sequencer, given the renderer's colour and whether the
-- rotation unit has just loaded the renderer. Then it primes the renderer
-- with Depth advances, eight clocks apart: each takes it six clocks.
--
-- A byte takes three clocks, 60 ns: D/CX and the bus change while WR is
-- high, WR goes low for a clock and rises in the third, when the panel
-- takes the byte. That leaves 40 ns of setup and 20 ns of hold; the
-- ILI9488 needs 10 ns of each, a 40 ns cycle and 15 ns pulses, which this
-- keeps even with the oscillator 1 % fast.
step :: Config -> Vec ProgramLength Op -> State -> (Colour, Bool) -> State
step config prog state (colour, loaded) = case prog !! pc s of
  SetReset _ -> next
  Wait _
    | count s > 1 -> s {count = count s - 1}
    | otherwise -> next
  Command _ -> byte next
  Parameter _ -> byte next
  Clear -> byte (nextPixelByte False white)
  Turn
    | count s > 0 ->
        (if count s == 1 then next else s {count = count s - 1})
          { advance = count s .&. 7 == 0
          }
    | loaded -> s {count = 8 * natToNum @Depth}
    | otherwise -> s
  Pixels -> byte (nextPixelByte True colour)
  Loop -> next
  where
    s = state {advance = False, turn = False}
    -- The one step after this one: the frame's first after the loop.
    next = enter config prog colour target s
    target = case prog !! pc s of
      Loop -> frameStart
      _ -> satSucc SatBound (pc s)
    byte done = case slot s of
      0 -> s {slot = 1, out = (out s) {lcdWrite = 0}}
      1 -> s {slot = 2, out = (out s) {lcdWrite = 1}}
      _ -> done
    nextPixelByte rendered c
      | byteOfPixel s == 0 =
          s {slot = 0, byteOfPixel = 1, out = write 1 (pixel s !! (1 :: Int)) (out s)}
      | count s > 1 = latch rendered c s {count = count s - 1}
      | otherwise = next

-- | Start step i of the program.
enter :: Config -> Vec ProgramLength Op -> Colour -> Index ProgramLength -> State -> State
enter config prog colour i s = case prog !! i of
  SetReset b -> s' {out = (out s) {lcdReset = b}}
  Wait n -> s' {count = n}
  Command b -> s' {out = write 0 b (out s)}
  Parameter b -> s' {out = write 1 b (out s)}
  Clear -> latch False white s' {count = natToNum @(Width * Height)}
  Turn -> s' {turn = True, count = 0, out = (out s) {led1 = 0}}
  Pixels -> latch True colour s' {count = natToNum @(Window * Window)}
  Loop ->
    s'
      { angle = angle s + angleStep config,
        frames = satSucc SatWrap (frames s),
        out = (out s) {led2 = if frames s == maxBound then complement (led2 (out s)) else led2 (out s)}
      }
  where
    s' = s {pc = i, slot = 0}

-- | Take a colour and start writing it, moving the renderer on to the next
-- pixel if the colour is its.
latch :: Bool -> Colour -> State -> State
latch rendered colour s =
  s
    { slot = 0,
      byteOfPixel = 0,
      pixel = colour,
      advance = rendered,
      out = write 1 (head colour) (out s)
    }

write :: Bit -> BitVector 8 -> Lcd -> Lcd
write dc b o = o {lcdData = dc, lcdBus = b, lcdWrite = 1}

-- | A function of the window's pixels as the renderer steps it at an angle:
-- its value at the window's first pixel, its step along a row, and its step
-- from the end of a row to the start of the next.
data Stepped = Stepped
  { startValue :: RotationValue,
    alongRow :: RotationValue,
    toNextRow :: RotationValue
  }
  deriving (Generic, NFDataX, Show)

-- | A function's gradient turned, before rounding: two sums of two
-- products, two math blocks each; and the function's value at the centre.
data Turning = Turning
  { alongSum :: Signed 36,
    downSum :: Signed 36,
    centreValue :: RotationValue
  }
  deriving (Generic, NFDataX)

-- | An angle's coarse part, of which a whole turn has 2^CoarseBits, and its
-- fine part.
type CoarseBits = AngleBits - FineBits

coarseAndFine :: Angle -> (Unsigned CoarseBits, Unsigned FineBits)
coarseAndFine = bitCoerce

-- | A quarter of a turn of coarse angles.
quarterTurn :: Unsigned CoarseBits
quarterTurn = natToNum @((2 ^ CoarseBits) `Div` 4)

-- | The sine and cosine of an angle, in 1/65536: the unit vector of its
-- coarse part, from a table of a whole turn, turned by its fine part, from
-- tables of the first fine angles. The rotation unit turns it with the
-- products it turns the functions with.
trig :: Angle -> (Signed 18, Signed 18)
trig a = unitTurned (turning (fineSine !! f, fineCosine !! f) (unit h))
  where
    (h, f) = coarseAndFine a

-- | The coarse angle's unit vector, as a function's gradient to turn.
unit :: Unsigned CoarseBits -> Linear
unit h = Linear (coarseSine !! (h + quarterTurn)) (coarseSine !! h) 0

-- | The sine and cosine from the products of turning a unit vector.
unitTurned :: Turning -> (Signed 18, Signed 18)
unitTurned t = (rounded (downSum t), rounded (alongSum t))
  where
    rounded p = truncateB (shiftR (p + bit 15) 16)

-- | Turning a function clockwise on the screen turns its gradient.
turning :: (Signed 18, Signed 18) -> Linear -> Turning
turning (s, c) f =
  Turning
    { alongSum = mul (gradientX f) c - mul (gradientY f) s,
      downSum = mul (gradientX f) s + mul (gradientY f) c,
      centreValue = atCentre f
    }

-- | The turned gradient, rounded to the function's unit, and the value at
-- the window's first pixel from the rounded steps: the stepped values are
-- then exactly those of the rounded gradient, which turns the function's
-- zero about the centre. The first pixel is (Window - 1) / 2 pixels left of
-- the centre and as many above it, so twice the value there is a whole
-- number, and the value itself rounded down.
turned :: Turning -> Stepped
turned t =
  Stepped
    { startValue = shiftR (2 * centreValue t - lastPixel * (along + down)) 1,
      alongRow = along,
      toNextRow = down - lastPixel * along
    }
  where
    shift = 16 + gradientExtra
    rounded p = truncateB (shiftR (p + bit (shift - 1)) shift) :: RotationValue
    along = rounded (alongSum t)
    down = rounded (downSum t)
    lastPixel = natToNum @(Window - 1)

-- | A function as the renderer steps it at an angle.
rotated :: Angle -> Linear -> Stepped
rotated a = turned . turning (trig a)

-- | The edges, the fills and the column, in the order the rotation unit
-- works them out and loads them: edge j of every lambda, for one edge after
-- the other, then the fills and the column.
type FunctionCount = Lambdas * Sides + Lambdas + 1

functions :: Vec FunctionCount Linear
functions = concat (transpose edges) ++ map fillFunction fills ++ columnFunction :> Nil

-- | A clock of the rotation unit's work.
data Work
  = -- | Look up the sine of the coarse angle
    CoarseSine
  | -- | Look up its cosine
    CoarseCosine
  | -- | Turn their unit vector by the fine angle
    TurnUnit
  | -- | Take the sine and cosine of the angle
    TakeTrig
  | -- | Turn a function, in the first pass or the second
    TurnFunction Bool (Index FunctionCount)
  | -- | Wait while the renderer takes in the first pass, turning its rings
    -- once: a clock a lambda
    Pause Phase
  deriving (Generic, NFDataX, Eq)

-- | What the rotation unit loads into the renderer for a function: in its
-- first pass the value at the window's first pixel, in its second the
-- steps.
data Load = Load
  { loadIndex :: Index FunctionCount,
    -- | The second pass
    loadSteps :: Bool,
    -- | The value at the first pixel, or the step to the next row
    loadRow :: RotationValue,
    loadAlong :: RotationValue
  }
  deriving (Generic, NFDataX)

-- | When started, works out the sine and cosine of the angle, then every
-- function at the angle, one a clock, twice. It loads them into the
-- renderer in order, each with its index and pass: first their values at
-- the window's first pixel, then their steps. One set of products does all
-- the turning.
rotation ::
  (HiddenClockResetEnable dom) =>
  Signal dom Bool ->
  Signal dom Angle ->
  Signal dom (Maybe Load)
rotation start angle' = result
  where
    work = register Nothing (nextWork <$> start <*> work)
    nextWork True _ = Just CoarseSine
    nextWork _ (Just CoarseSine) = Just CoarseCosine
    nextWork _ (Just CoarseCosine) = Just TurnUnit
    nextWork _ (Just TurnUnit) = Just TakeTrig
    nextWork _ (Just TakeTrig) = Just (TurnFunction False 0)
    nextWork _ (Just (TurnFunction steps i))
      | i < maxBound = Just (TurnFunction steps (i + 1))
      | not steps = Just (Pause 0)
    nextWork _ (Just (Pause n))
      | n < maxBound = Just (Pause (n + 1))
      | otherwise = Just (TurnFunction True 0)
    nextWork _ _ = Nothing
    (coarse, fine) = unbundle (coarseAndFine <$> angle')
    -- The coarse angle's sine and cosine, from one table.
    coarseValue = (\h w -> coarseSine !! (if w == Just CoarseCosine then h + quarterTurn else h)) <$> coarse <*> work
    hSin = regEn 0 ((== Just CoarseSine) <$> work) coarseValue
    hCos = regEn 0 ((== Just CoarseCosine) <$> work) coarseValue
    trig' = regEn (0, 0) ((== Just TakeTrig) <$> work) (unitTurned <$> products')
    products' = register (turning (0, 0) (unit 0)) (turnInput <$> work <*> hCos <*> hSin <*> fine <*> trig')
    turnInput w hc hs f sc = case w of
      Just TurnUnit -> turning (fineSine !! f, fineCosine !! f) (Linear hc hs 0)
      Just (TurnFunction _ i) -> turning sc (functions !! i)
      _ -> turning sc (functions !! (0 :: Int))
    turnedIndex = register Nothing (index <$> work)
    index (Just (TurnFunction steps i)) = Just (steps, i)
    index _ = Nothing
    result = register Nothing (fmap . load <$> products' <*> turnedIndex)
    load p (steps, i) =
      let f = turned p
       in Load i steps (if steps then toNextRow f else startValue f) (alongRow f)

-- | The lambda the renderer is at, in the six clocks of a pixel.
type Phase = Index Lambdas

-- | The renderer's stages after its rings: the pixel's lambda, picked in
-- the six clocks an advance starts, then its segment, the products and the
-- colour, which move on at advances. The sequencer primes them with as
-- many advances at the start of each frame.
type Depth = 4

-- | The colour of the pixel the renderer is at, Depth pixels behind its
-- rings. At an advance, the rings turn for six clocks, a lambda a clock:
-- each lambda's functions reach the heads of the rings, where the renderer
-- tests whether the pixel is in the lambda, and move on to the next pixel.
--
-- Loading puts the rings at the window's first pixel. A start clears
-- their values, and the rotation unit's first pass puts the values at the
-- first pixel in place of the steps to the next row. Turning the rings once
-- as at the end of a row adds them to the cleared values, and the second
-- pass loads the steps. So the adders take in the values too.
renderer ::
  forall dom.
  (HiddenClockResetEnable dom, HasSynchronousReset dom) =>
  Signal dom Bool ->
  Signal dom (Maybe Load) ->
  Signal dom Bool ->
  Signal dom Colour
renderer clear load advance' = colour
  where
    phase = mux (advance' .||. transferStart) (pure (Just 0)) (register Nothing (nextPhase <$> phase))
    nextPhase (Just k) | k < maxBound = Just (k + 1)
    nextPhase _ = Nothing
    ringsTurn = isJust <$> phase
    lastPhase = (== Just maxBound) <$> phase
    -- The turn after the first pass.
    transferStart = register False (lastStart <$> load)
    lastStart (Just l) = not (loadSteps l) && loadIndex l == maxBound
    lastStart _ = False
    transferring = transferStart .||. inTransfer
    inTransfer = register False (transferring .&&. (not <$> lastPhase))
    atEnd = endOfRow .||. transferring
    -- The column of the pixel the rings are at.
    x = register (0 :: Index Window) (column <$> load <*> lastPhase <*> x)
    column (Just _) _ _ = 0
    column _ True x' = satSucc SatWrap x'
    column _ _ x' = x'
    endOfRow = (== maxBound) <$> x
    lambdas = natToNum @Lambdas
    edgeRings :: Vec Sides (Signal dom (Ring Lambdas EdgeValue EdgeStep))
    edgeRings =
      map
        (\j -> ring clear (loadOf (lambdas * fromIntegral j) (lambdas * fromIntegral j + lambdas - 1) <$> load) ringsTurn atEnd)
        indicesI
    fillRing :: Signal dom (Ring Lambdas FillValue FillStep)
    fillRing = ring clear (loadOf (lambdas * natToNum @Sides) (maxBound - 1) <$> load) ringsTurn atEnd
    -- The logo's column moves on to the next pixel at the last lambda.
    columnRing :: Signal dom (Ring 1 ColumnValue ColumnStep)
    columnRing = ring clear (loadOf maxBound maxBound <$> load) lastPhase atEnd
    heads = bundle (map (fmap (head . ringValues)) edgeRings)
    found =
      register Nothing
        $ (\k v es t f -> maybe f (\k' -> choose k' (insideLambda k' v es) t f) k)
        <$> phase
        <*> (head . ringValues <$> columnRing)
        <*> heads
        <*> (head . ringValues <$> fillRing)
        <*> found
    segment = regEn Nothing advance' (segmentOf <$> found)
    product' = regEn Nothing advance' (products <$> segment)
    colour = regEn white advance' (finish <$> product')

-- | The loads of functions lo to hi.
loadOf :: Index FunctionCount -> Index FunctionCount -> Maybe Load -> Maybe Load
loadOf lo hi (Just l) | lo <= loadIndex l && loadIndex l <= hi = Just l
loadOf _ _ _ = Nothing

-- | One function's values for n lambdas, with their steps along a row and
-- to the next row.
data Ring n v s = Ring
  { ringValues :: Vec n v,
    ringAlongs :: Vec n s,
    ringRows :: Vec n v
  }
  deriving (Generic, NFDataX)

-- | A ring of values of a linear function of the pixel position. Loads
-- shift steps in at the end; clearing zeroes the values. Turning moves the
-- head to the end, stepped along the row or, at the end of a row, to the
-- start of the next: so there is one adder, at the end, and the steps
-- choose between loading and turning there too.
ring ::
  (HiddenClockResetEnable dom, HasSynchronousReset dom, KnownNat n, KnownNat v, KnownNat s) =>
  Signal dom Bool ->
  Signal dom (Maybe Load) ->
  Signal dom Bool ->
  Signal dom Bool ->
  Signal dom (Ring (n + 1) (Signed v) (Signed s))
ring clear load turns endOfRow = Ring <$> values <*> alongs <*> rows
  where
    values =
      withReset (orReset hasReset (unsafeFromActiveHigh clear))
        $ register (repeat 0) (nextValues <$> load <*> turns <*> endOfRow <*> values <*> alongs <*> rows)
    nextValues Nothing True atEnd vs as rs =
      evaluated (vs <<+ (head vs + if atEnd then head rs else resize (head as)))
    nextValues _ _ _ vs _ _ = vs
    alongs = register (repeat 0) (nextAlongs <$> load <*> turns <*> alongs)
    nextAlongs (Just l) _ as | loadSteps l = evaluated (as <<+ resize (loadAlong l))
    nextAlongs Nothing True as = as <<+ head as
    nextAlongs _ _ as = as
    rows = register (repeat 0) (nextRows <$> load <*> turns <*> rows)
    nextRows (Just l) _ rs = evaluated (rs <<+ resize (loadRow l))
    nextRows Nothing True rs = rs <<+ head rs
    nextRows _ _ rs = rs

-- | A register evaluates a vector but not its elements; evaluating them
-- too keeps the simulation from piling up sums nobody looked at. In
-- hardware this is nothing.
evaluated :: Vec n a -> Vec n a
evaluated vs = foldr seq vs vs

-- | Whether a pixel is in lambda k, from its column in the logo's frame and
-- the lambda's edge functions: when an odd number of its edges cross the
-- column above the pixel. Each end is compared with the column once, so the
-- two edges of an end agree on which side of it the pixel is.
insideLambda :: Phase -> ColumnValue -> Vec Sides EdgeValue -> Bool
insideLambda k v values = foldr xor False (zipWith3 crosses rightOf (rotateLeftS rightOf d1) values)
  where
    rightOf = map (\c -> shiftR v columnShift >= c) (endColumns !! k)
    crosses r r' value = r /= r' && value >= 0

-- | Lambda k's turn at a pixel: the pixel is in the last lambda it is
-- inside, the last in SVG order as the SVG paints them, with that lambda's
-- gradient parameter clamped to [0, 1]. Lambda 0 starts afresh.
choose :: Phase -> Bool -> FillValue -> Maybe (Phase, FillValue) -> Maybe (Phase, FillValue)
choose k isIn t found
  | isIn = Just (k, max 0 (min 65536 t))
  | k == 0 = Nothing
  | otherwise = found

-- | The gradient segment and the distance into it.
segmentOf :: Maybe (Phase, FillValue) -> Maybe (Phase, Index 2, Signed 18)
segmentOf = fmap $ \(k, t) ->
  let ss = segments (fills !! k)
      i = if t >= from (ss !! (1 :: Index 2)) then 1 else 0
   in (k, i, resize (t - from (ss !! i)))

-- | The products of the segment's slopes with the distance, plus its
-- bases: one math block a channel.
products :: Maybe (Phase, Index 2, Signed 18) -> Maybe (Vec 3 (Signed 36))
products = fmap $ \(k, i, d) ->
  let s = segments (fills !! k) !! i
   in zipWith (\b m -> mul d m + b) (base s) (slope s)

-- | The colour from the products: each channel clamped to its levels.
finish :: Maybe (Vec 3 (Signed 36)) -> Colour
finish Nothing = white
finish (Just ps) = hi :> lo :> Nil
  where
    (hi, lo) =
      split
        ( pack (level (ps !! (0 :: Int)) :: Unsigned 5)
            ++# pack (level (ps !! (1 :: Int)) :: Unsigned 6)
            ++# pack (level (ps !! (2 :: Int)) :: Unsigned 5)
        )

level :: forall n. (KnownNat n) => Signed 36 -> Unsigned n
level p
  | c < 0 = 0
  | c > fromIntegral (maxBound :: Unsigned n) = maxBound
  | otherwise = fromIntegral c
  where
    c = shiftR p colourShift

-- | The sequencer, the rotation unit and the renderer.
core :: (HiddenClockResetEnable dom, HasSynchronousReset dom) => Config -> Signal dom Lcd
core config = lcd
  where
    (lcd, advance', turn', angle') =
      unbundle
        ( moore
            (step config (program config))
            (\s -> (out s, advance s, turn s, angle s))
            initial
            (bundle (colour, loaded))
        )
    load = rotation turn' angle'
    loaded = maybe False (\l -> loadSteps l && loadIndex l == maxBound) <$> load
    colour = renderer turn' load advance'

topEntity :: Clock Dom50 -> Reset Dom50 -> Signal Dom50 Lcd
topEntity clk rst = withClockResetEnable clk (resetSynchronizer clk rst) enableGen (core hardware)
{-# ANN
  topEntity
  ( Synthesize
      { t_name = "nixos_logo_core",
        t_inputs = [PortName "CLK", PortName "RESET_N"],
        t_output =
          PortProduct
            ""
            [ PortName "LCD_RST",
              PortName "LCD_CS",
              PortName "LCD_RS",
              PortName "LCD_WR",
              PortName "LCD_RD",
              PortName "LCD_D",
              PortName "LED1",
              PortName "LED2",
              PortName "LED3"
            ]
      }
  )
  #-}
