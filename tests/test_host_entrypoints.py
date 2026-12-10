import sys
from unittest.mock import patch
import pytest
from host import main


@pytest.mark.parametrize('args,entry', [
    ([], 'launch_web_tray'), (['gui'], 'launch_web_tray'),
    (['web', '--minimized'], 'launch_web_tray'), (['run'], 'cmd_run'),
])
def test_modern_entrypoints(args, entry, monkeypatch):
    monkeypatch.setattr(sys, 'argv', ['host', *args])
    with patch.object(main, entry) as launch, patch.object(main, 'remove_legacy_unlock_files'):
        main.main()
    launch.assert_called_once()


@pytest.mark.parametrize('args', [['--legacy-gui'], ['gui', '--legacy-gui']])
def test_retired_shortcut_explains_migration(args, monkeypatch, capsys):
    monkeypatch.setattr(sys, 'argv', ['host', *args])
    with patch.object(main, 'launch_web_tray') as launch, pytest.raises(SystemExit) as exc:
        main.main()
    assert exc.value.code == 2
    assert 'subcomando web' in capsys.readouterr().err
    launch.assert_not_called()
