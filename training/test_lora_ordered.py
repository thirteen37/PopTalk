from lora_ordered import iterate_batches


class Rows:
    """A stand-in dataset: row i's tokens are [id + 1], its raw row {"id": id}."""

    def __init__(self, ids):
        self._data = [{"id": i} for i in ids]

    def __len__(self):
        return len(self._data)

    def __getitem__(self, i):
        return [self._data[i]["id"] + 1], 0


def order(ids, seed=61):
    return [int(b[0][0, 0]) - 1 for b in iterate_batches(Rows(ids), 1, 64, seed=seed)]


def test_every_row_once_per_epoch():
    assert sorted(order(range(50))) == list(range(50))


def test_added_rows_keep_the_shared_rows_order():
    base, grown = order(range(100)), order(range(130))
    assert [i for i in grown if i < 100] == base


def test_another_seed_is_another_order():
    assert order(range(100), seed=61) != order(range(100), seed=62)


def test_same_seed_same_order():
    assert order(range(100)) == order(range(100))


def test_config_seed_reads_flag_then_config(tmp_path):
    from lora_ordered import config_seed
    cfg = tmp_path / "c.yaml"
    cfg.write_text("seed: 61\n")
    assert config_seed(["x", "--config", str(cfg)]) == 61
    assert config_seed(["x", "--config", str(cfg), "--seed", "62"]) == 62
    assert config_seed(["x"]) == 0
