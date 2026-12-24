//! PWM on the GPTW in sawtooth-wave PWM mode 1, as an embedded-hal
//! `SetDutyCycle`, out of the GTIOCnB pins of two channels:
//!
//! - GPTW8 on PF05 (GTIOC8B): the user LED LED1 of the EK-RX74N and the
//!   EK-RX74M;
//! - GPTW14 on P807 (GTIOC14B): the user LED LED2.
//!
//! Each channel counts up from 0 to GTPR and starts again, so the period is
//! GTPR + 1 counts. GTIOCnB goes high at the end of each cycle and low on
//! the GTCCRB compare match (GTIOR.GTIOB = 01001b, manual table 24.4): the
//! output is high for GTCCRB counts at the start of each period. Duty 0 and
//! full are the forced levels of GTUDDTYC.OBDTY. A new duty cycle goes to
//! GTCCRE, GTCCRB's buffer (GTBER.CCRB = 01b), which takes effect at the
//! end of the cycle, so there are no odd pulses. The channels have their
//! own registers, so the two can run at the same time, each with its own
//! frequency.
//!
//! The count clock (GTCLK) is PCLKD: GTCLKCR.BPEN = 1, the synchronous
//! clock, set before the GPTW leaves module stop (the asynchronous one,
//! GPTCLK, is not set up by [`crate::clock`]). GTCLKCR and the module stop
//! (MSTPCRE.MSTPE31) are common to all channels: the first channel set up
//! does both. The count clock goes through a prescaler of GTCLK / 1, 2, 4,
//! ... 1024 (GTCR.TPCS), the smallest that fits the period in at most 65535
//! counts, for the finest duty steps that fit `SetDutyCycle`'s u16.
//!
//! Registers at the channels' secure addresses (GPTW8 at 0x8742C800,
//! GPTW14 at 0x8742CE00), addressed directly.

use core::convert::Infallible;
use core::ptr::{read_volatile, write_volatile};

use embedded_hal::pwm::{ErrorType, SetDutyCycle};

use crate::clock::Clocks;
use crate::gpio::{Function, Pin};
use crate::mstp::{self, Mstpcr};
use crate::pac;
use crate::timeout::OutOfRange;

// Channel registers, offsets from the channel's base
const GTCR: usize = 0x2c;
const GTUDDTYC: usize = 0x30;
const GTIOR: usize = 0x34;
const GTBER: usize = 0x40;
const GTCNT: usize = 0x48;
const GTCCRB: usize = 0x50;
const GTCCRE: usize = 0x58;
const GTPR: usize = 0x64;
const GTPBR: usize = 0x68;
const GTCLKCR: *mut u32 = 0x8742_bf10_usize as _;
const MSTPCRE: *const u32 = 0x8780_3010_usize as _;

// GTCR
const CST: u32 = 1 << 0;
const TPCS_SHIFT: u32 = 23;
// GTUDDTYC: count up; OBDTY = 10b (0 %) or 11b (100 %) forces GTIOCnB.
const UD: u32 = 1 << 0;
const OBDTY_0: u32 = 0b10 << 24;
const OBDTY_100: u32 = 0b11 << 24;
// GTIOR: GTIOCnB output enabled, initial low, high at the end of a cycle,
// low on the GTCCRB compare match.
const GTIOR_B: u32 = 1 << 24 | 0b01001 << 16;
// GTBER.CCRB = 01b: GTCCRE is GTCCRB's single buffer.
const GTBER_CCRB_SINGLE: u32 = 0b01 << 18;

/// PSEL of GTIOC8B on PF05 and of GTIOC14B on P807.
const PSEL_GTIOC8B: u8 = 0b000_0011;
const PSEL_GTIOC14B: u8 = 0b000_0011;

mod sealed {
    pub trait Sealed {}
}

/// A GPTW channel that [`Pwm`] drives: GPTW8 or GPTW14.
pub trait Channel: sealed::Sealed {
    /// The secure address of the channel's registers.
    const BASE: usize;
}

impl sealed::Sealed for pac::Gptw8 {}
impl Channel for pac::Gptw8 {
    const BASE: usize = 0x8742_c800;
}

impl sealed::Sealed for pac::Gptw14 {}
impl Channel for pac::Gptw14 {
    const BASE: usize = 0x8742_ce00;
}

/// The timing of a PWM frequency: the prescaler and the period.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Timing {
    /// The count clock divider (GTCLK / 2^`tpcs`).
    pub tpcs: u8,
    /// The period in counts (GTPR + 1), 2 to 65535.
    pub period: u16,
    /// The resulting frequency in Hz (rounded down).
    pub hz: u32,
}

impl Timing {
    /// The smallest prescaler whose period for `hz` (rounded to the
    /// nearest count) fits in 65535 counts. `None` if `hz` is 0, above
    /// GTCLK / 2 or below about GTCLK / (1024 x 65535) (1.8 Hz at 120 MHz).
    pub fn new(gtclk: u32, hz: u32) -> Option<Self> {
        if hz == 0 {
            return None;
        }
        for tpcs in 0..=10u8 {
            let div = 1u64 << tpcs;
            let period = (gtclk as u64 + div * hz as u64 / 2) / (div * hz as u64);
            if period > 65535 {
                continue;
            }
            if period < 2 {
                return None;
            }
            let hz = (gtclk as u64 / (div * period)) as u32;
            return Some(Timing { tpcs, period: period as u16, hz });
        }
        None
    }
}

/// A GPTW channel as a PWM output on its GTIOCnB pin: GPTW8 on PF05
/// ([`gptw8`](Pwm::gptw8)) or GPTW14 on P807 ([`gptw14`](Pwm::gptw14)).
/// The defaults are GPTW8's.
pub struct Pwm<G = pac::Gptw8, const P: usize = 0x0f, const N: u8 = 5> {
    gpt: G,
    timing: Timing,
    pin: Pin<P, N, Function>,
}

impl Pwm<pac::Gptw8, 0x0f, 5> {
    /// Sets up GPTW8 (GTCLKCR.BPEN, then the GPTW out of module stop,
    /// MSTPCRE.MSTPE31, if no channel did yet) in sawtooth-wave PWM mode 1
    /// at the frequency nearest `hz` of PCLKD and starts it with duty 0
    /// (low), then switches PF05 to GTIOC8B.
    ///
    /// Panics where [`try_gptw8`](Self::try_gptw8) returns [`OutOfRange`].
    pub fn gptw8<M>(gpt: pac::Gptw8, pin: Pin<0x0f, 5, M>, hz: u32, clocks: &Clocks) -> Self {
        Self::try_gptw8(gpt, pin, hz, clocks).expect("PWM frequency out of range")
    }

    /// [`gptw8`](Self::gptw8), or [`OutOfRange`] (the peripheral and pin
    /// dropped) if `hz` is out of range (see [`Timing::new`]), or if the
    /// GPTW already left module stop with the asynchronous clock (GTCLKCR
    /// can only change before).
    pub fn try_gptw8<M>(
        gpt: pac::Gptw8,
        pin: Pin<0x0f, 5, M>,
        hz: u32,
        clocks: &Clocks,
    ) -> Result<Self, OutOfRange> {
        Self::try_new(gpt, pin, PSEL_GTIOC8B, hz, clocks)
    }
}

impl Pwm<pac::Gptw14, 0x08, 7> {
    /// [`gptw8`](Pwm::gptw8) for GPTW14 out of P807 (GTIOC14B).
    pub fn gptw14<M>(gpt: pac::Gptw14, pin: Pin<0x08, 7, M>, hz: u32, clocks: &Clocks) -> Self {
        Self::try_gptw14(gpt, pin, hz, clocks).expect("PWM frequency out of range")
    }

    /// [`try_gptw8`](Pwm::try_gptw8) for GPTW14 out of P807 (GTIOC14B).
    pub fn try_gptw14<M>(
        gpt: pac::Gptw14,
        pin: Pin<0x08, 7, M>,
        hz: u32,
        clocks: &Clocks,
    ) -> Result<Self, OutOfRange> {
        Self::try_new(gpt, pin, PSEL_GTIOC14B, hz, clocks)
    }
}

impl<G: Channel, const P: usize, const N: u8> Pwm<G, P, N> {
    fn reg(off: usize) -> *mut u32 {
        (G::BASE + off) as *mut u32
    }

    fn try_new<M>(
        gpt: G,
        pin: Pin<P, N, M>,
        psel: u8,
        hz: u32,
        clocks: &Clocks,
    ) -> Result<Self, OutOfRange> {
        let timing = Timing::new(clocks.pclkd, hz).ok_or(OutOfRange)?;
        let r = Self::reg;
        unsafe {
            if read_volatile(MSTPCRE) & 1 << 31 != 0 {
                write_volatile(GTCLKCR, 1);
                mstp::start(Mstpcr::E, 31);
            }
            if read_volatile(GTCLKCR) & 1 == 0 {
                return Err(OutOfRange);
            }
            // Stopped, sawtooth-wave PWM mode 1, the prescaler.
            write_volatile(r(GTCR), (timing.tpcs as u32) << TPCS_SHIFT);
            write_volatile(r(GTUDDTYC), UD | OBDTY_0);
            write_volatile(r(GTIOR), GTIOR_B);
            write_volatile(r(GTBER), GTBER_CCRB_SINGLE);
            write_volatile(r(GTPR), timing.period as u32 - 1);
            write_volatile(r(GTPBR), timing.period as u32 - 1);
            write_volatile(r(GTCCRB), 0);
            write_volatile(r(GTCCRE), 0);
            write_volatile(r(GTCNT), 0);
            write_volatile(r(GTCR), (timing.tpcs as u32) << TPCS_SHIFT | CST);
        }
        let pin = pin.into_function(psel);
        Ok(Pwm { gpt, timing, pin })
    }

    /// The prescaler, the period and the frequency in use.
    pub fn timing(&self) -> Timing {
        self.timing
    }

    /// Stops the channel (the pin goes low, GTIOR.OBDFLT) and gives it and
    /// the pin back.
    pub fn free(self) -> (G, Pin<P, N, Function>) {
        let gtcr = Self::reg(GTCR);
        unsafe { write_volatile(gtcr, read_volatile(gtcr) & !CST) };
        (self.gpt, self.pin)
    }
}

impl<G: Channel, const P: usize, const N: u8> ErrorType for Pwm<G, P, N> {
    type Error = Infallible;
}

impl<G: Channel, const P: usize, const N: u8> SetDutyCycle for Pwm<G, P, N> {
    /// The period in counts.
    fn max_duty_cycle(&self) -> u16 {
        self.timing.period
    }

    /// Sets the high time to `duty` counts of the period (clamped to it),
    /// from the end of the current cycle.
    fn set_duty_cycle(&mut self, duty: u16) -> Result<(), Infallible> {
        let duty = duty.min(self.timing.period);
        let r = Self::reg;
        unsafe {
            if duty == 0 {
                write_volatile(r(GTUDDTYC), UD | OBDTY_0);
            } else if duty == self.timing.period {
                write_volatile(r(GTUDDTYC), UD | OBDTY_100);
            } else {
                write_volatile(r(GTCCRE), duty as u32);
                write_volatile(r(GTUDDTYC), UD);
            }
        }
        Ok(())
    }
}
