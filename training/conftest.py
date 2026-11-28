"""No GPU for the decider tests (owner ruling, #75)."""
import mlx.core as mx

mx.set_default_device(mx.cpu)
