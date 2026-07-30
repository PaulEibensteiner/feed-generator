from atproto import DidInMemoryCache, IdResolver, verify_jwt
from atproto.exceptions import (
    TokenDecodeError,
    TokenExpiredSignatureError,
    TokenImmatureSignatureError,
    TokenInvalidAudienceError,
    TokenInvalidIssuedAtError,
    TokenInvalidSignatureError,
)
from flask import Request

from . import surreal
from .config import SERVICE_DID
from .logger import logger

_CACHE = DidInMemoryCache()
_ID_RESOLVER = IdResolver(cache=_CACHE)

_AUTHORIZATION_HEADER_NAME = "Authorization"
_AUTHORIZATION_HEADER_VALUE_PREFIX = "Bearer "

# SurrealDB table of DIDs allowed to use this feed generator; see
# indexer/src/database/definitions.rs. Rows are added manually by an
# operator -- the indexer/server never seed or grant access automatically.
_AUTHORIZED_USER_TABLE = "authorized_user"


class AuthorizationError(Exception): ...


class NotAllowlistedError(AuthorizationError):
    """Raised when the requester's DID is valid but not on the feed allowlist."""


def is_authorized(did: str) -> bool:
    """Return whether did has a row in the authorized_user allowlist table.

    Fails closed: any error querying SurrealDB (including it being
    unreachable) is treated as "not authorized" rather than letting the
    request through.

    Args:
        did: The canonical DID to check (e.g. the JWT ``iss`` claim).

    Returns:
        ``True`` if did is allowlisted, ``False`` otherwise (including on
        lookup failure).
    """
    try:
        result = surreal.query(
            "SELECT * FROM type::record($table, $key);",
            {"table": _AUTHORIZED_USER_TABLE, "key": surreal.did_to_key(did)},
        )
    except Exception:
        logger.exception("Allowlist check failed for %s; denying request", did)
        return False
    return bool(result)


def validate_auth(request: "Request") -> str:
    """Validate authorization header.

    Verifies the JWT signature by resolving the signer's DID,
    validates the audience (aud) claim against the service's DID,
    and checks expiration.

    Args:
        request: The request to validate.

    Returns:
        :obj:`str`: Requester DID (iss claim).

    Raises:
        :obj:`AuthorizationError`: If the authorization header is invalid.
        :obj:`NotAllowlistedError`: If the JWT is valid but the requester's
            DID is not on the feed allowlist.
    """
    auth_header = request.headers.get(_AUTHORIZATION_HEADER_NAME)
    if not auth_header:
        raise AuthorizationError("Authorization header is missing")

    if not auth_header.startswith(_AUTHORIZATION_HEADER_VALUE_PREFIX):
        raise AuthorizationError("Invalid authorization header")

    jwt = auth_header[len(_AUTHORIZATION_HEADER_VALUE_PREFIX) :].strip()

    try:
        payload = verify_jwt(
            jwt,
            _ID_RESOLVER.did.resolve_atproto_key,
            own_did=SERVICE_DID,
        )
        requester_did = payload.iss
        if not requester_did:
            raise AuthorizationError("Token is missing an issuer (iss) claim")
        if not is_authorized(requester_did):
            raise NotAllowlistedError(f"DID not authorized: {requester_did}")
        return requester_did
    except TokenInvalidSignatureError as e:
        raise AuthorizationError("Invalid signature") from e
    except TokenInvalidAudienceError as e:
        raise AuthorizationError("Invalid audience") from e
    except TokenExpiredSignatureError as e:
        raise AuthorizationError("Token expired") from e
    except (TokenImmatureSignatureError, TokenInvalidIssuedAtError) as e:
        # verify_jwt() validates iat/exp with zero leeway, so small clock skew
        # between this server and the token issuer can otherwise crash the
        # request with an unhandled 500 instead of a clean 401.
        raise AuthorizationError("Token not yet valid (clock skew)") from e
    except TokenDecodeError as e:
        raise AuthorizationError("Malformed token") from e
