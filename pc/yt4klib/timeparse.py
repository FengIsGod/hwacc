"""Parse a start time given as SS, MM:SS or HH:MM:SS (seconds may have decimals)."""


def parse_start(s: str | None) -> float:
    if s is None:
        return 0.0
    parts = s.strip().split(":")
    if not s.strip() or len(parts) > 3:
        raise ValueError(f"bad start time {s!r}: use SS, MM:SS or HH:MM:SS")
    try:
        values = [float(p) for p in parts]
    except ValueError:
        raise ValueError(f"bad start time {s!r}: use SS, MM:SS or HH:MM:SS") from None
    if any(v < 0 for v in values) or any(v >= 60 for v in values[1:]):
        raise ValueError(f"bad start time {s!r}: minutes/seconds must be 0-59")
    total = 0.0
    for v in values:
        total = total * 60 + v
    return total
