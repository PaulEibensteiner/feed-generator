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

from .config import SERVICE_DID


_CACHE = DidInMemoryCache()
_ID_RESOLVER = IdResolver(cache=_CACHE)

_AUTHORIZATION_HEADER_NAME = 'Authorization'
_AUTHORIZATION_HEADER_VALUE_PREFIX = 'Bearer '


class AuthorizationError(Exception):
    ...


def validate_auth(request: 'Request') -> str:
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
    """
    auth_header = request.headers.get(_AUTHORIZATION_HEADER_NAME)
    if not auth_header:
        raise AuthorizationError('Authorization header is missing')

    if not auth_header.startswith(_AUTHORIZATION_HEADER_VALUE_PREFIX):
        raise AuthorizationError('Invalid authorization header')

    jwt = auth_header[len(_AUTHORIZATION_HEADER_VALUE_PREFIX) :].strip()

    try:
        payload = verify_jwt(
            jwt,
            _ID_RESOLVER.did.resolve_atproto_key,
            own_did=SERVICE_DID,
        )
        return payload.iss
    except TokenInvalidSignatureError as e:
        raise AuthorizationError('Invalid signature') from e
    except TokenInvalidAudienceError as e:
        raise AuthorizationError('Invalid audience') from e
    except TokenExpiredSignatureError as e:
        raise AuthorizationError('Token expired') from e
    except (TokenImmatureSignatureError, TokenInvalidIssuedAtError) as e:
        # verify_jwt() validates iat/exp with zero leeway, so small clock skew
        # between this server and the token issuer can otherwise crash the
        # request with an unhandled 500 instead of a clean 401.
        raise AuthorizationError('Token not yet valid (clock skew)') from e
    except TokenDecodeError as e:
        raise AuthorizationError('Malformed token') from e
