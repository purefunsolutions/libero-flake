-- SPDX-FileCopyrightText: 2026 Mika Tammi
-- SPDX-License-Identifier: MIT
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE NumericUnderscores #-}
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
-- After setting the panel up and clearing it, the design draws frame after
-- frame into the square the logo turns in, a step of the angle further
-- each time. LED1 lights when the frames start, and LED2 toggles every 64
-- frames.
--
-- @nixos_logo.v@ clocks this module from the SmartFusion 2's on-chip 50 MHz
-- oscillator and resets it at power-up and with SW1.
module NixosLogo where

import Clash.Prelude
import Geometry

-- | The on-chip 25/50 MHz RC oscillator at 50 MHz. The reset is active
-- low and asynchronous: the power-on reset and SW1.
createDomain
  vSystem
    { vName = "Dom50",
      vPeriod = 20000,
      vResetKind = Asynchronous,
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

-- | Red, green and blue.
type Colour = Vec 3 (Unsigned 8)

white :: Colour
white = repeat 255

-- | The panel's two bytes of a colour, RGB 5-6-5, each channel rounded:
-- round(c * levels / 255) is (p + (p >> 8)) >> 8 with p = c * levels + 128.
rgb565 :: Colour -> Vec 2 (BitVector 8)
rgb565 colour = hi :> lo :> Nil
  where
    (hi, lo) =
      split
        ( pack (rounded 31 (colour !! (0 :: Int)) :: Unsigned 5)
            ++# pack (rounded 63 (colour !! (1 :: Int)) :: Unsigned 6)
            ++# pack (rounded 31 (colour !! (2 :: Int)) :: Unsigned 5)
        )
    rounded :: (KnownNat n) => Unsigned 16 -> Unsigned 8 -> Unsigned n
    rounded levels c =
      let p = resize c * levels + 128
       in resize ((p + shiftR p 8) `shiftR` 8)

-- | The sequencer's state. 'out' is the register driving the pins.
data State = State
  { pc :: Index ProgramLength,
    -- | Clock of the byte being written
    slot :: Index 3,
    -- | Clocks left of a wait, or advances left of priming the renderer
    count :: Unsigned 23,
    -- | Pixels left of the screen or the window, this one included
    pixelsLeft :: Unsigned 18,
    -- | Byte of the pixel being written
    byteOfPixel :: Index 2,
    pixel :: Vec 2 (BitVector 8),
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
      pixelsLeft = 0,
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
-- rotation unit has just loaded the renderer.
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
    | count s > 1 -> s {count = count s - 1, advance = True}
    | count s == 1 -> next {advance = True}
    | loaded -> s {count = natToNum @Depth}
    | otherwise -> s
  Pixels -> byte (nextPixelByte True colour)
  Loop ->
    enter
      prog
      colour
      frameStart
      s
        { angle = angle s + angleStep config,
          frames = satSucc SatWrap (frames s),
          out = (out s) {led2 = if frames s == maxBound then complement (led2 (out s)) else led2 (out s)}
        }
  where
    s = state {advance = False, turn = False}
    next = enter prog colour (satSucc SatBound (pc s)) s
    byte done = case slot s of
      0 -> s {slot = 1, out = (out s) {lcdWrite = 0}}
      1 -> s {slot = 2, out = (out s) {lcdWrite = 1}}
      _ -> done
    nextPixelByte rendered c
      | byteOfPixel s == 0 =
          s {slot = 0, byteOfPixel = 1, out = write 1 (pixel s !! (1 :: Int)) (out s)}
      | pixelsLeft s > 1 = latch rendered c s {pixelsLeft = pixelsLeft s - 1}
      | otherwise = next

-- | Start step i of the program.
enter :: Vec ProgramLength Op -> Colour -> Index ProgramLength -> State -> State
enter prog colour i s = case prog !! i of
  SetReset b -> s' {out = (out s) {lcdReset = b}}
  Wait n -> s' {count = n}
  Command b -> s' {out = write 0 b (out s)}
  Parameter b -> s' {out = write 1 b (out s)}
  Clear -> latch False white s' {pixelsLeft = natToNum @(Width * Height)}
  Turn -> s' {turn = True, count = 0, out = (out s) {led1 = 0}}
  Pixels -> latch True colour s' {pixelsLeft = natToNum @(Window * Window)}
  Loop -> s'
  where
    s' = s {pc = i, slot = 0}

-- | Take a colour and start writing it, moving the renderer on to the next
-- pixel if the colour is its.
latch :: Bool -> Colour -> State -> State
latch rendered colour s =
  s
    { slot = 0,
      byteOfPixel = 0,
      pixel = bytes,
      advance = rendered,
      out = write 1 (head bytes) (out s)
    }
  where
    bytes = rgb565 colour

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

-- | Products of a function's gradient with the cosine and the sine, one
-- math block each, and the function's value at the centre.
data Turning = Turning
  { xCos :: Signed 36,
    ySin :: Signed 36,
    xSin :: Signed 36,
    yCos :: Signed 36,
    centreValue :: RotationValue
  }
  deriving (Generic, NFDataX)

-- | sin(2 pi a / Angles) in 1/65536, from the table of its first quarter.
sine :: Angle -> Signed 18
sine a = case a `div` quarter of
  0 -> quarterSine !! i
  1 -> quarterSine !! (quarter - i)
  2 -> negate (quarterSine !! i)
  _ -> negate (quarterSine !! (quarter - i))
  where
    quarter = natToNum @(Angles `Div` 4)
    i = a `mod` quarter

cosine :: Angle -> Signed 18
cosine a = sine (a + natToNum @(Angles `Div` 4))

-- | Turning a function clockwise on the screen turns its gradient.
turning :: (Signed 18, Signed 18) -> Linear -> Turning
turning (s, c) f =
  Turning
    { xCos = mul (gradientX f) c,
      ySin = mul (gradientY f) s,
      xSin = mul (gradientX f) s,
      yCos = mul (gradientY f) c,
      centreValue = atCentre f
    }

-- | The turned gradient, rounded to the function's unit, and the value at
-- the window's first pixel from the rounded steps: the stepped values are
-- then exactly those of the rounded gradient, which turns the function's
-- zero about the centre. The first pixel is (Window - 1) / 2 pixels left of
-- the centre and as many above it.
turned :: Turning -> Stepped
turned t =
  Stepped
    { startValue = centreValue t - shiftR (lastPixel * (along + down) + 1) 1,
      alongRow = along,
      toNextRow = down - lastPixel * along
    }
  where
    shift = 16 + gradientExtra
    rounded p = truncateB (shiftR (p + bit (shift - 1)) shift) :: RotationValue
    along = rounded (xCos t - ySin t)
    down = rounded (xSin t + yCos t)
    lastPixel = natToNum @(Window - 1)

-- | A function as the renderer steps it at an angle.
rotated :: Angle -> Linear -> Stepped
rotated a = turned . turning (sine a, cosine a)

-- | The edges, the fills and the column, in the order the rotation unit
-- works them out and loads them.
type FunctionCount = EdgeCount + 7

functions :: Vec FunctionCount Linear
functions = map edgeFunction edges ++ map fillFunction fills ++ columnFunction :> Nil

-- | When started, works out every function at the angle, one a clock, and
-- loads them into the renderer in order, the last one with its index.
rotation ::
  (HiddenClockResetEnable dom) =>
  Signal dom Bool ->
  Signal dom Angle ->
  Signal dom (Maybe (Index FunctionCount, Stepped))
rotation start angle' = result
  where
    trig = regEn (0, 0) start ((\a -> (sine a, cosine a)) <$> angle')
    feed = register Nothing (feedNext <$> start <*> feed)
    feedNext True _ = Just 0
    feedNext _ (Just i) | i < maxBound = Just (i + 1)
    feedNext _ _ = Nothing
    products' = register Nothing ((\sc -> fmap (\i -> (i, turning sc (functions !! i)))) <$> trig <*> feed)
    result = register Nothing (fmap (fmap turned) <$> products')

-- | The renderer's pipeline stages after the stepped functions; the
-- sequencer primes it with as many advances at the start of each frame.
type Depth = 4

-- | The colour of the pixel the renderer is at, Depth pixels behind the
-- stepped functions. Loading them puts them at the window's first pixel;
-- the stages move on only at advances.
renderer ::
  (HiddenClockResetEnable dom) =>
  Signal dom (Maybe (Index FunctionCount, Stepped)) ->
  Signal dom Bool ->
  Signal dom Colour
renderer load advance' = colour
  where
    x = register (0 :: Index Window) (column <$> load <*> advance' <*> x)
    column (Just _) _ _ = 0
    column _ True x' = satSucc SatWrap x'
    column _ _ x' = x'
    endOfRow = (== maxBound) <$> x
    lastEdge = natToNum @(EdgeCount - 1)
    lastFill = natToNum @(EdgeCount + 5)
    edgeValues = stepped (loadOf 0 lastEdge <$> load) advance' endOfRow
    fillValues = stepped (loadOf (lastEdge + 1) lastFill <$> load) advance' endOfRow
    columnValue = only <$> stepped (loadOf maxBound maxBound <$> load) advance' endOfRow
    only :: Vec 1 ColumnValue -> ColumnValue
    only = head
    picked = regEn Nothing advance' (pick <$> (insideOf <$> columnValue <*> edgeValues) <*> fillValues)
    segment = regEn Nothing advance' (segmentOf <$> picked)
    product' = regEn Nothing advance' (products <$> segment)
    colour = regEn white advance' (finish <$> product')

-- | The loads of functions lo to hi.
loadOf ::
  Index FunctionCount ->
  Index FunctionCount ->
  Maybe (Index FunctionCount, Stepped) ->
  Maybe Stepped
loadOf lo hi (Just (i, f)) | lo <= i && i <= hi = Just f
loadOf _ _ _ = Nothing

-- | Linear functions of the pixel position. Loads shift in at the end; at
-- every advance, each adds its step along the row or, at the end of a row,
-- its step to the start of the next.
stepped ::
  (HiddenClockResetEnable dom, KnownNat n, KnownNat w) =>
  Signal dom (Maybe Stepped) ->
  Signal dom Bool ->
  Signal dom Bool ->
  Signal dom (Vec n (Signed w))
stepped load advance' endOfRow = values
  where
    alongs = register (repeat 0) (shiftIn alongRow <$> load <*> alongs)
    rows = register (repeat 0) (shiftIn toNextRow <$> load <*> rows)
    values = register (repeat 0) (next <$> load <*> advance' <*> endOfRow <*> values <*> alongs <*> rows)
    shiftIn field l vs = maybe vs (\f -> evaluated (vs <<+ resize (field f))) l
    next (Just f) _ _ vs _ _ = evaluated (vs <<+ resize (startValue f))
    next _ True atEnd vs as rs = evaluated (zipWith3 (\v a r -> v + if atEnd then r else a) vs as rs)
    next _ _ _ vs _ _ = vs

-- | A register evaluates a vector but not its elements; evaluating them
-- too keeps the simulation from piling up sums nobody looked at. In
-- hardware this is nothing.
evaluated :: Vec n a -> Vec n a
evaluated vs = foldr seq vs vs

-- | The lambdas a pixel is in, from its column in the logo's frame and its
-- edge functions: those with an odd number of edges crossing its column
-- above it. The ends of the edges are compared with the column once each,
-- so the two edges of an end agree on which side the pixel is.
insideOf :: ColumnValue -> Vec EdgeCount EdgeValue -> Vec 6 Bool
insideOf v values = map inLambda indicesI
  where
    rightOf = map (\c -> shiftR v columnShift >= c) endColumns
    counts = zipWith3 (\e r value -> r /= rightOf !! nextEnd e && value >= 0) edges rightOf values
    inLambda k = foldr xor False (zipWith (\e c -> lambda e == k && c) edges counts)

-- | The lambda a pixel is in, the last in SVG order as the SVG paints
-- them, and its gradient parameter clamped to [0, 1].
pick :: Vec 6 Bool -> Vec 6 FillValue -> Maybe (Index 6, FillValue)
pick inside ts = foldl choose Nothing (zip3 indicesI inside ts)
  where
    choose found (k, isIn, t) = if isIn then Just (k, max 0 (min 65536 t)) else found

-- | The gradient segment and the distance into it.
segmentOf :: Maybe (Index 6, FillValue) -> Maybe (Index 6, Index 2, Signed 18)
segmentOf = fmap $ \(k, t) ->
  let ss = segments (fills !! k)
      i = if t >= from (ss !! (1 :: Index 2)) then 1 else 0
   in (k, i, resize (t - from (ss !! i)))

-- | The segment's base colour and the products of its slopes with the
-- distance, one math block each.
products :: Maybe (Index 6, Index 2, Signed 18) -> Maybe (Colour, Vec 3 (Signed 36))
products = fmap $ \(k, i, d) ->
  let s = segments (fills !! k) !! i
   in (base s, map (mul d) (slope s))

finish :: Maybe (Colour, Vec 3 (Signed 36)) -> Colour
finish Nothing = white
finish (Just (bases, ps)) = zipWith channel bases ps
  where
    channel b p =
      let v = fromIntegral b + shiftR (p + bit (slopeShift - 1)) slopeShift :: Signed 36
       in if v < 0 then 0 else if v > 255 then 255 else fromIntegral v

-- | The sequencer, the rotation unit and the renderer.
core :: (HiddenClockResetEnable dom) => Config -> Signal dom Lcd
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
    loaded = (== Just maxBound) . fmap fst <$> load
    colour = renderer load advance'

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
