"""Check the mathematical models in INDEXED.md. Requires z3-solver only here."""

from z3 import And, BitVecs, Bool, If, Implies, Ints, Not, Or, Solver, sat, unsat


def prove(name, claim, *assumptions):
    solver = Solver()
    solver.add(*assumptions)
    if solver.check() != sat:
        raise AssertionError(f"{name}: inconsistent or undecided assumptions")
    solver.add(Not(claim))
    result = solver.check()
    if result != unsat:
        raise AssertionError(f"{name}: {solver.model() if result == sat else solver.reason_unknown()}")
    print(f"{name}: no counterexample")


# CaptionTimeline and FullCaptionJob. Init with the first end time
# (all parsed ends are positive). Induction step for any nonempty prefix.
prev, end, at = Ints("prev end at")
latest = If(prev > end, prev, end)
prove("prefix and batch maximum",
      And(latest >= prev, (latest > at) == Or(prev > at, end > at)))

# cut = first prefix maximum strictly greater than at, or length.
# For an ordered prefix array, prefix[mid] <= at iff mid < cut.
lo, hi, cut = Ints("lo hi cut")
mid = (lo + hi) / 2
left = If(mid < cut, mid + 1, lo)
right = If(mid < cut, hi, mid)
bracket = And(0 <= lo, lo <= cut, cut <= hi)
prove("binary search step", And(lo <= left, left <= cut, cut <= right, right <= hi,
                                right - left < hi - lo), bracket, lo < hi)
prove("binary search exit", lo == cut, bracket, lo >= hi)

# For an arbitrary cue i, the loop examines exactly the region i >= cut
# up to the last start in the horizon. Earlier ends are bounded by at.
i, start, horizon, later = Ints("i start horizon later")
visible = And(end > at, start <= horizon)
prove("window membership", And(i >= cut, visible) == visible,
      Implies(i < cut, end <= at))
prove("ordered early stop", later > horizon, start > horizon, later >= start)

# BtCatalog.browseMeasured. Each flag denotes an eligible grade after all
# source, freshness, revocation, upgrade and user filters.
grades = (720, 1080, 1440, 2160)
measured = [Bool(f"measured_{g}") for g in grades]
advertised = [Bool(f"advertised_{g}") for g in grades]
best = first = 0
for grade, m, a in zip(grades, measured, advertised):
    best = If(And(m, grade > best), grade, best)
    first = If(a, grade, first)  # first match in descending order
rank = If(first > best, first, best)
prove("measured-only candidates", (best > 0) == Or(*measured))
for grade in grades:
    eligible = [flag for g, m, a in zip(grades, measured, advertised) if g >= grade for flag in (m, a)]
    prove(f"mixed rank >= {grade}", (rank >= grade) == Or(*eligible))

# stream/src/transport.rs. 33-bit arithmetic is modulo 2^33.
x, y, delta = BitVecs("x y delta", 33)
prove("PTS and DTS separation", (x + delta) - (y + delta) == x - y)
base, shift, extension = Ints("base shift extension")
wrap = 1 << 33
pcr = ((base + shift) % wrap) * 300 + extension
prove("PCR offset and extension",
      And(pcr % 300 == extension, pcr == (base * 300 + extension + 300 * shift) % (300 * wrap)),
      0 <= extension, extension < 300)
