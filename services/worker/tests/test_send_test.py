from unittest.mock import AsyncMock, patch

import pytest

from nebula_worker.adapters.base import EmailSendError
from nebula_worker.send_test import SUBJECT, main
from nebula_worker.settings import Settings

SAVED = Settings(email_from="Saved <saved@example.test>")


@pytest.fixture(autouse=True)
def _saved_in_the_panel(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr("nebula_worker.send_test.effective", AsyncMock(return_value=SAVED))


def test_sends_one_message_and_says_so(capsys: pytest.CaptureFixture[str]) -> None:
    adapter = AsyncMock()
    adapter.send.return_value = "id-1"
    with patch("nebula_worker.send_test.build_adapter", return_value=adapter) as build:
        assert main(["owner@example.test"]) == 0
    # The way the worker itself sends, not the installer's older answers.
    build.assert_called_once_with(SAVED)
    adapter.send.assert_awaited_once()
    assert adapter.send.await_args.kwargs["to"] == "owner@example.test"
    assert adapter.send.await_args.kwargs["subject"] == SUBJECT
    assert "sent to owner@example.test" in capsys.readouterr().out


def test_a_refusal_is_reported_not_raised(capsys: pytest.CaptureFixture[str]) -> None:
    adapter = AsyncMock()
    adapter.send.side_effect = EmailSendError("Resend rejected the message: 403")
    with patch("nebula_worker.send_test.build_adapter", return_value=adapter):
        assert main(["owner@example.test"]) == 1
    assert "not sent: Resend rejected the message: 403" in capsys.readouterr().err


def test_a_missing_key_file_is_reported_not_raised(capsys: pytest.CaptureFixture[str]) -> None:
    with patch("nebula_worker.send_test.build_adapter", side_effect=ValueError("no key file")):
        assert main(["owner@example.test"]) == 1
    assert "not sent: no key file" in capsys.readouterr().err


@pytest.mark.parametrize("args", [[], ["not-an-address"], ["a@b", "c@d"]])
def test_needs_one_address(args: list[str]) -> None:
    assert main(args) == 2
