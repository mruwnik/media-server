import pytest

import mpd_rating


class FakeMPD:
    """Answers `sticker find` from a {uri: sticker value} dict."""

    def __init__(self, stickers):
        self.stickers = stickers

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        pass

    def command(self, *parts):
        return self.try_command(*parts)

    def try_command(self, *parts):
        if parts[:2] == ("sticker", "find"):
            return [line for uri, value in self.stickers.items()
                    for line in (f"file: {uri}", f"sticker: rating={value}")]
        if parts[:2] == ("sticker", "delete"):
            self.stickers.pop(parts[3], None)
        return []


@pytest.fixture
def library(tmp_path, monkeypatch):
    music, bin_root = tmp_path / "Music", tmp_path / "Music.bin"
    music.mkdir()
    monkeypatch.setattr(mpd_rating, "MUSIC_ROOT", str(music))
    monkeypatch.setattr(mpd_rating, "BIN_ROOT", str(bin_root))
    monkeypatch.setattr(mpd_rating, "LEDGER", str(bin_root / ".removed.tsv"))
    return music


def reap(monkeypatch, stickers, cap=20):
    monkeypatch.setattr(mpd_rating, "MPD", lambda: FakeMPD(stickers))
    return mpd_rating.cmd_reap(cap)


def add_tracks(music, count):
    names = [f"t{i:02}.opus" for i in range(count)]
    for name in names:
        (music / name).write_bytes(b"not audio")
    return names


@pytest.mark.parametrize("one_star, cap, binned, status", [
    (3, 20, 3, 0),
    (20, 20, 20, 0),
    (25, 20, 20, mpd_rating.EXIT_REFUSED),
    (5, 0, 0, mpd_rating.EXIT_REFUSED),
])
def test_reap_bins_at_most_cap_per_run(library, monkeypatch, one_star, cap, binned, status):
    names = add_tracks(library, one_star)
    keeper = library / "keeper.opus"
    keeper.write_bytes(b"not audio")

    result = reap(monkeypatch, {**{n: "2" for n in names}, "keeper.opus": "10"}, cap)

    assert result == status
    assert len([n for n in names if not (library / n).exists()]) == binned
    assert len(mpd_rating.read_ledger()) == binned
    assert keeper.exists()


@pytest.mark.parametrize("uri", [
    "../outside.opus",
    "sub/../../outside.opus",
    "{outside}",
])
def test_reap_leaves_files_outside_the_library_alone(library, monkeypatch, uri):
    outside = library.parent / "outside.opus"
    outside.write_bytes(b"not audio")

    result = reap(monkeypatch, {uri.format(outside=outside): "2"})

    assert result == mpd_rating.EXIT_REFUSED
    assert outside.read_bytes() == b"not audio"
    assert mpd_rating.read_ledger() == []
