-- Behavioural stand-in for cpu_mul.vhd's altera_mult_add (64x64 -> 128).
--
-- The megafunction is configured with input_a0/b0_latency_clock = CLOCK0 and
-- output_register = CLOCK0, i.e. two register stages: operands in, product
-- out. cpu.vhd sets hiloWait <= 4 when it latches the operands and reads
-- mulResult when hiloWait reaches 1 -- four clocks later. cpu_FPU.vhd is
-- tighter: it reads mul_result in the clock MUL_stage2 is set, exactly two
-- clocks after cpu.vhd latched mul1/mul2, so the latency here is EXACTLY TWO
-- and must stay so.
--
-- SGI: THE TWO STAGES ARE BALANCED. The first version did the whole 64x64
-- in stage 1 and used stage 2 as a plain register: 9.9 ns of cells over 47
-- levels in build 54's fit (docs/design/cpu-100mhz.md step 0), the longest
-- logic in the CPU and twice what a 10 ns clock allows. Now stage 1 forms
-- the four 33x33 partial products and stage 2 adds them:
--
--    a = a_hi * 2^32 + a_lo      (a_hi signed or unsigned per `sign`,
--    b = b_hi * 2^32 + b_lo       a_lo and b_lo always unsigned)
--    a*b = hh * 2^64 + (hl + lh) * 2^32 + ll
--
-- Every half is widened to 33 bits signed (sign- or zero-extended as the
-- mode says), so one signed multiplier serves both modes and every partial
-- product fits 66 bits. The sum is exact in 128 bits in two's complement,
-- which is what both consumers take. Same latency, same result.
--
-- `sign` is wired to both signa and signb, so the operands are either both
-- signed or both unsigned; there is no mixed case to model.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity cpu_mul is
   port (
      clk       : in  std_logic;
      sign      : in  std_logic;
      value1_in : in  std_logic_vector(63 downto 0);
      value2_in : in  std_logic_vector(63 downto 0);
      result    : out std_logic_vector(127 downto 0)
   );
end entity;

architecture sim of cpu_mul is
   signal pp_hh : signed(65 downto 0) := (others => '0');
   signal pp_hl : signed(65 downto 0) := (others => '0');
   signal pp_lh : signed(65 downto 0) := (others => '0');
   signal pp_ll : signed(65 downto 0) := (others => '0');
begin
   process (clk)
      variable a_hi, a_lo, b_hi, b_lo : signed(32 downto 0);
      variable sum                    : signed(127 downto 0);
   begin
      if rising_edge(clk) then
         -- stage 1: partial products
         a_lo := signed('0' & value1_in(31 downto 0));
         b_lo := signed('0' & value2_in(31 downto 0));
         if sign = '1' then
            a_hi := signed(value1_in(63) & value1_in(63 downto 32));
            b_hi := signed(value2_in(63) & value2_in(63 downto 32));
         else
            a_hi := signed('0' & value1_in(63 downto 32));
            b_hi := signed('0' & value2_in(63 downto 32));
         end if;
         pp_hh <= a_hi * b_hi;
         pp_hl <= a_hi * b_lo;
         pp_lh <= a_lo * b_hi;
         pp_ll <= a_lo * b_lo;

         -- stage 2: the sum
         sum := resize(pp_ll, 128)
              + shift_left(resize(pp_hl, 128), 32)
              + shift_left(resize(pp_lh, 128), 32)
              + shift_left(resize(pp_hh, 128), 64);
         result <= std_logic_vector(sum);
      end if;
   end process;
end architecture;
