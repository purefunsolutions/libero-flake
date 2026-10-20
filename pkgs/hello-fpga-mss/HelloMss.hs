-- SPDX-FileCopyrightText: 2026 Mika Tammi
-- SPDX-License-Identifier: MIT
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE NoImplicitPrelude #-}

-- | The SmartFusion 2's eNVM, read by the fabric through the
-- microcontroller subsystem (MSS): an AHB-Lite master on the MSS's FIC_0
-- reads the words of an eNVM client one by one, over and over, and checks
-- each pass. The client's last word is a hash of the others, which
-- @envm-data.py@ wrote with them: starting from 0, the hash is rotated left
-- by one bit and exclusive-ored with each word in turn. LED1 lights once a
-- pass checked out, LED3 once one did not or the bus answered with an
-- error, and LED2 blinks.
--
-- @hello_mss.v@ clocks this module and the MSS from the on-chip oscillator
-- through a CCC, and connects this module to the MSS's FIC_0 slave
-- interface. The client's place and size come from the module @Client@,
-- which @package.nix@ writes.
module HelloMss where

import Clash.Prelude
import Client (Words, base)

-- | The CCC's GL0: 50 MHz from the on-chip oscillator, the MSS's clock too.
-- The reset is active low and asynchronous: power-on, until the PLL locked
-- and the MSS left reset.
createDomain
  vSystem
    { vName = "Dom50",
      vPeriod = 20000,
      vResetKind = Asynchronous,
      vResetPolarity = ActiveLow
    }

-- | A read's address phase, which lasts until the slave takes the address,
-- and its data phase, until the slave answers. The next read's address
-- phase follows: one read at a time.
data Phase = Address | Data
  deriving (Generic, NFDataX, Eq, Show)

data Master = Master
  { phase :: Phase,
    -- | The word being read.
    word :: Index Words,
    -- | The hash of the words before it.
    hash :: BitVector 32,
    -- | An error response in this pass.
    errors :: Bool,
    -- | The last whole pass checked out.
    passed :: Bool,
    -- | A pass did not.
    failed :: Bool,
    blink :: Unsigned 25
  }
  deriving (Generic, NFDataX, Show)

start :: Master
start =
  Master
    { phase = Address,
      word = 0,
      hash = 0,
      errors = False,
      passed = False,
      failed = False,
      blink = 0
    }

-- | A clock cycle, given the slave's HRDATA, HREADYOUT and HRESP. A phase
-- ends at the clock edge where HREADYOUT is high.
step :: Master -> (BitVector 32, Bit, Bit) -> Master
step m (hrdata, hready, hresp) = next {blink = blink m + 1}
  where
    next = case phase m of
      Address | hready == high -> m {phase = Data}
      Data | hready == high -> answered
      _ -> m
    errorResponse = hresp == high
    answered
      | word m == maxBound =
          m
            { phase = Address,
              word = 0,
              hash = 0,
              errors = False,
              passed = ok,
              failed = failed m || not ok
            }
      | otherwise =
          m
            { phase = Address,
              word = word m + 1,
              hash = rotateL (hash m) 1 `xor` hrdata,
              errors = errors m || errorResponse
            }
      where
        ok = hrdata == hash m && not (errors m || errorResponse)

-- | HADDR and HTRANS: the word's address, NONSEQ in the address phase and
-- IDLE in the data phase.
bus :: Master -> (BitVector 32, BitVector 2)
bus m = (base + (resize (pack (word m)) `shiftL` 2), if phase m == Address then 0b10 else 0b00)

-- | The LEDs, which light when driven low.
leds :: Master -> (Bit, Bit, Bit)
leds m =
  ( boolToBit (not (passed m)),
    complement (msb (pack (blink m))),
    boolToBit (not (failed m))
  )

topEntity ::
  Clock Dom50 ->
  Reset Dom50 ->
  Signal Dom50 (BitVector 32) ->
  Signal Dom50 Bit ->
  Signal Dom50 Bit ->
  Signal Dom50 (BitVector 32, BitVector 2, Bit, Bit, Bit)
topEntity clk rst hrdata hready hresp =
  withClockResetEnable clk rst enableGen
    $ let master = register start (step <$> master <*> bundle (hrdata, hready, hresp))
          (haddr, htrans) = unbundle (bus <$> master)
          -- The pins straight from flip-flops.
          (led1, led2, led3) = unbundle (register (high, high, high) (leds <$> master))
       in bundle (haddr, htrans, led1, led2, led3)
{-# ANN
  topEntity
  ( Synthesize
      { t_name = "hello_mss_core",
        t_inputs =
          [ PortName "CLK",
            PortName "RESET_N",
            PortName "HRDATA",
            PortName "HREADY",
            PortName "HRESP"
          ],
        t_output =
          PortProduct
            ""
            [ PortName "HADDR",
              PortName "HTRANS",
              PortName "LED1",
              PortName "LED2",
              PortName "LED3"
            ]
      }
  )
  #-}
