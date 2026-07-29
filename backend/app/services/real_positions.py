from dataclasses import dataclass

from sqlalchemy.orm import Session

from app.db.models.exchange_account import AccountMode, ExchangeName
from app.db.models.observability import AuditLog
from app.exchanges.factory import create_exchange_adapter
from app.exchanges.http_client import (
    ExchangeHttpClient,
    ExchangeHttpRequestError,
    SignedExchangeHttpClient,
)
from app.services.exchange_accounts import get_exchange_credentials, get_owned_account


class RealPositionsBlockedError(RuntimeError):
    def __init__(self, reasons: tuple[str, ...]) -> None:
        super().__init__("real positions read is blocked")
        self.reasons = reasons


class RealPositionsAuthenticationError(RuntimeError):
    def __init__(self, *, failure_type: str, exchange_code: str | None = None) -> None:
        super().__init__("exchange positions request failed")
        self.failure_type = failure_type
        self.exchange_code = exchange_code


@dataclass(frozen=True)
class RealPosition:
    symbol: str
    side: str | None
    quantity: str | None
    entry_price: str | None
    unrealized_pnl: str | None
    leverage: str | None


@dataclass(frozen=True)
class RealPositionsResult:
    exchange_account_id: str
    exchange_name: ExchangeName
    positions: tuple[RealPosition, ...]


def read_real_positions(
    db: Session,
    *,
    user_id: str,
    exchange_account_id: str,
    http_client: ExchangeHttpClient | None = None,
) -> RealPositionsResult:
    account = get_owned_account(db, user_id=user_id, account_id=exchange_account_id)
    reasons: list[str] = []
    if account is None:
        reasons.append("account not found")
    else:
        if not account.is_active:
            reasons.append("exchange account must be active")
        if account.account_mode != AccountMode.REAL:
            reasons.append("account mode must be REAL")
        if account.exchange_name != ExchangeName.OKX:
            reasons.append("only OKX production positions are enabled")
        if account.trading_enabled:
            reasons.append("trading must remain disabled for position display")

    credentials = (
        get_exchange_credentials(db, user_id=user_id, exchange_account_id=account.id)
        if account is not None
        else None
    )
    if account is not None and credentials is None:
        reasons.append("production API credentials must be configured")
    if reasons:
        raise RealPositionsBlockedError(tuple(reasons))

    client = http_client or SignedExchangeHttpClient(
        exchange_name=ExchangeName.OKX,
        rest_base_url="https://www.okx.com",
    )
    adapter = create_exchange_adapter(
        ExchangeName.OKX,
        testnet_adapters_enabled=True,
        http_client=client,
        credentials=credentials,
        okx_demo_trading=False,
    )
    try:
        positions = tuple(_sanitize_position(item) for item in adapter.get_positions())
    except ExchangeHttpRequestError as exc:
        _write_audit(
            db,
            user_id=user_id,
            exchange_account_id=account.id,
            loaded=False,
            failure_type=exc.failure_type,
            exchange_code=exc.exchange_code,
        )
        raise RealPositionsAuthenticationError(
            failure_type=exc.failure_type,
            exchange_code=exc.exchange_code,
        ) from exc
    except Exception as exc:
        _write_audit(
            db,
            user_id=user_id,
            exchange_account_id=account.id,
            loaded=False,
            failure_type="unexpected_error",
        )
        raise RealPositionsAuthenticationError(failure_type="unexpected_error") from exc

    _write_audit(
        db,
        user_id=user_id,
        exchange_account_id=account.id,
        loaded=True,
        position_count=len(positions),
    )
    return RealPositionsResult(
        exchange_account_id=account.id,
        exchange_name=account.exchange_name,
        positions=positions,
    )


def _sanitize_position(item: dict[str, object]) -> RealPosition:
    symbol = item.get("symbol")
    if not isinstance(symbol, str) or not symbol.strip():
        raise ValueError("exchange position symbol is missing")
    return RealPosition(
        symbol=symbol.strip().upper(),
        side=_optional_text(item.get("side")),
        quantity=_optional_text(item.get("quantity")),
        entry_price=_optional_text(item.get("entry_price")),
        unrealized_pnl=_optional_text(item.get("unrealized_pnl")),
        leverage=_optional_text(item.get("leverage")),
    )


def _optional_text(value: object) -> str | None:
    if value is None:
        return None
    return str(value)


def _write_audit(
    db: Session,
    *,
    user_id: str,
    exchange_account_id: str,
    loaded: bool,
    position_count: int | None = None,
    failure_type: str | None = None,
    exchange_code: str | None = None,
) -> None:
    payload: dict[str, object] = {
        "exchange_name": ExchangeName.OKX.value,
        "account_mode": AccountMode.REAL.value,
        "read_only": True,
        "loaded": loaded,
    }
    if position_count is not None:
        payload["position_count"] = position_count
    if failure_type is not None:
        payload["failure_type"] = failure_type
    if exchange_code is not None:
        payload["exchange_code"] = exchange_code
    db.add(
        AuditLog(
            user_id=user_id,
            exchange_account_id=exchange_account_id,
            action="real.read_only.positions.loaded",
            severity="INFO" if loaded else "WARNING",
            payload=payload,
        )
    )
    db.commit()
