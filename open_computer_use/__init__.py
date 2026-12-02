"""Native background desktop operations, driven by a caller that chooses each one."""

from .desktop import Desktop, StaleWindow

__all__ = ["Desktop", "StaleWindow"]
__version__ = "0.1.1"
