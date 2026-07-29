from typing import Any

import pytest
from sqlalchemy import select
from sqlalchemy.orm import Session

from app.db.models.exchange_account import AccountMode, ExchangeName
from app.db.models.observability import AuditLog
from app.exchanges.http_client import (
    ExchangeCredentials,
    ExchangeHttpRequestError,
    ExchangeSecurityType,
)
from app.services.exchange_accounts import create_account, upsert_api_key_secret
from app.services.real_positions import (
    RealPositionsAuthenticationError,
    RealPositionsBlockedError,
    read_real_positions,
)
from app.services.users import create_user


class FakePositionsClient:
    def __init__(self) -> None:
        self.calls: list[tuple[str, dict[str, str] | None, ExchangeSecurityType]] = []

    def get_public(
        self,
        path: str,
        params: dict[str, str] | None = None,
    ) -> dict[str, Any]:
        raise AssertionError("public request is not expected")

    def get_private(
        self,
        path: str,
        *,
        credentials: ExchangeCredentials,
        params: dict[str, str] | None = None,
        security_type: ExchangeSecurityType = ExchangeSecurityType.SIGNED,
    ) -> dict[str, Any]:
        self.calls.append((path, params, security_type))
        return {
            "data": [
                {
                    "instId": "BTC-USDT-SWAP",
                    "posSide": "long",
                    "pos": "0.001",
                    "avgPx": "80000",
                    "upl": "1.25",
                    "lever": "2",
                    "apiKey": credentials.api_key,
                }
            ]
        }


class FailingPositionsClient(FakePositionsClient):
    def get_private(
        self,
        path: str,
        *,
        credentials: ExchangeCredentials,
        params: dict[str, str] | None = None,
        security_type: ExchangeSecurityType = ExchangeSecurityType.SIGNED,
    ) -> dict[str, Any]:
        raise ExchangeHttpRequestError(
            failure_type="authentication_failed",
            status_code=401,
            exchange_code="50111",
        )


def _create_real_account(db: Session, *, trading_enabled: bool = False):
    user = create_user(
        db,
        email="positions-owner@example.com",
        username="positions-owner",
        password="very-strong-password",
    )
    account = create_account(
        db,
        user_id=user.id,
        data={
            "exchange_name": ExchangeName.OKX,
            "account_label": "OKX positions read-only",
            "account_mode": AccountMode.REAL,
            "trading_enabled": trading_enabled,
        },
    )
    upsert_api_key_secret(
        db,
        user_id=user.id,
        exchange_account_id=account.id,
        api_key="positions-api-key",
        api_secret="positions-api-secret",
        passphrase="positions-passphrase",
    )
    return user, account


def test_real_positions_reads_sanitized_okx_positions(db_session: Session) -> None:
    user, account = _create_real_account(db_session)
    client = FakePositionsClient()

    result = read_real_positions(
        db_session,
        user_id=user.id,
        exchange_account_id=account.id,
        http_client=client,
    )

    assert len(result.positions) == 1
    position = result.positions[0]
    assert position.symbol == "BTC-USDT-SWAP"
    assert position.side == "long"
    assert position.quantity == "0.001"
    assert position.entry_price == "80000"
    assert position.unrealized_pnl == "1.25"
    assert position.leverage == "2"
    assert client.calls == [
        ("/api/v5/account/positions", None, ExchangeSecurityType.SIGNED)
    ]
    audit = db_session.scalar(
        select(AuditLog).where(AuditLog.action == "real.read_only.positions.loaded")
    )
    assert audit is not None
    assert audit.payload["position_count"] == 1
    assert "positions-api-key" not in str(audit.payload)


def test_real_positions_blocks_trading_enabled_account(db_session: Session) -> None:
    user, account = _create_real_account(db_session, trading_enabled=True)
    client = FakePositionsClient()

    with pytest.raises(RealPositionsBlockedError, match="blocked") as error:
        read_real_positions(
            db_session,
            user_id=user.id,
            exchange_account_id=account.id,
            http_client=client,
        )

    assert "trading must remain disabled" in " ".join(error.value.reasons)
    assert client.calls == []


def test_real_positions_keeps_exchange_failure_metadata_safe(
    db_session: Session,
) -> None:
    user, account = _create_real_account(db_session)

    with pytest.raises(RealPositionsAuthenticationError) as error:
        read_real_positions(
            db_session,
            user_id=user.id,
            exchange_account_id=account.id,
            http_client=FailingPositionsClient(),
        )

    assert error.value.failure_type == "authentication_failed"
    audit = db_session.scalar(
        select(AuditLog).where(AuditLog.action == "real.read_only.positions.loaded")
    )
    assert audit is not None
    assert audit.payload["failure_type"] == "authentication_failed"
    assert "positions-api-key" not in str(audit.payload)
