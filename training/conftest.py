"""No GPU for the decider tests (owner ruling, #75)."""
import mlx.core as mx

mx.set_default_device(mx.cpu)


def pytest_configure(config):
    config.addinivalue_line("markers", "model: loads E2B and runs on the GPU")
