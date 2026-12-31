"""A fake GitHub Actions issuer's fixtures: three RSA keys, the JWK and JWKS that publish them, the claims of a token
CI would send, and a minter that signs a token RS256.

The port of `crates/hostkeeper-oidc/src/testkit.rs` (the parts that need no server: the TLS issuer of the Rust crate
is the scripted `FakeKeys` and the scripted document getter of `hostkeeper_oidc`'s tests). Nothing here imports
`hostkeeper_oidc`: a token is made with komira's `crypto.rsa_sha256_sign` and its keys' `n` and `e` are read out of the
PKCS#8 DER with komira's ASN.1 helpers, never with the code under test.

The three keys are the fixtures of `crates/hostkeeper-oidc/testdata` (`k1`, `k2`, `k3`: 2048-bit PKCS#8 DER made once
with `openssl genpkey`), used by no deployment: a test that signs with them proves the verifier, nothing else.
"""

from crypto import rsa_sha256_sign
from crypto.cert.asn1 import (
    ASN1_CLASS_UNIVERSAL,
    ASN1_TAG_INTEGER,
    ASN1_TAG_OCTET_STRING,
    ASN1_TAG_SEQUENCE,
    der_expect_tag,
    der_parse_integer_to_bytes,
)
from encoding import base64_decode, base64_url_encode_nopad
from json import JsonValue

comptime NOW: UInt64 = 1800000000
"""The fixed "now" of the tests, in unix seconds."""

comptime AUDIENCE = "hostkeeper-test"
"""The audience of `config_text` and of `good_claims`."""

comptime WORKFLOW = "example-org/example-repo/.github/workflows/ci-check.yml@refs/heads/main"
"""The `job_workflow_ref` of `good_claims`, which `config_text` allows."""

comptime WORKFLOW_REF = "example-org/example-repo/.github/workflows/deploy.yml@refs/heads/main"
"""The `workflow_ref` claim of `good_claims`: the workflow that started the run."""

comptime ISSUER_HOST = "issuer.test"
"""The default host of a fake issuer: its URL is `https://issuer.test`."""

comptime STATIC_ISSUER = "https://token.example"
"""The issuer of the tests that open no connection: nothing listens there."""

comptime _K1_PKCS8 = (
    "MIIEvAIBADANBgkqhkiG9w0BAQEFAASCBKYwggSiAgEAAoIBAQDK3R5BXVJAAYg0NRt6ZXj6V16EPdc3Fr+FAp14nROaaf2f"
    "4N3Zm82RGyzx8qC0451liwAnPk+uO5OnuF0JrdMm7mJB0t8WXFCcKZZVQSWcepy8mbskB2hiED1WUYcFy56f4O5qmOys/lZn"
    "X9HsY7DHkdpFbp7Osd3YBPr8VrUlvLVS42maE+aqA8aeoQ4sWZQkf8ElUfNWg/30sbMc7z7g+bzfuLEwggdaOnBGYYZYS/j8"
    "rnIgbgLPYAljN+NP4oirXzmdNq8fnGFPTvH2w3+wGPBkZIfVfEikPet7ypgobkadJwAPQD+BqYvDVfs8Xc0HLf7BRJhbqwbe"
    "ZIhst9GjAgMBAAECggEANfvhsUNEQAQoWrxHM6sNJpFZdZd/TgmfraWkghRKwyyxcXpFj0MG0TaKH1iRq5FmsT7sK4VJbvQr"
    "ttY46/p11kZZn2qeMzUdvnDSsJ1FhP6b9xRx2ISgInhv2iiX5dLpw2H4ECXh1adZFulI078zq+gETbXCTP7IKlQo9j2ctw2n"
    "SfjBFLj+8h913cK0vogP+7OBuQAX6mLPDb1SExSipKusUYvhRfuk9mMyuSEKActu3FPodyc5OEcRjYZCa+2BXm7ZU7WJT6sC"
    "IFlOzZvojKA4/povTYkir6e3EdPMUFpa5yl/mkaM11EQDuJkoVSLrvFz6b6QAUVFc1ph6h1UAQKBgQDuWNlsof395lL84FBm"
    "tknRNn3MSTPDBWsDKceEKLxSJG1Ed3cckGalBgSQFTaCbVOHeaNJpLrYP4y1B00s6sVJbw/nXL4/oirfe6GJ6lDbq0T9GuaO"
    "BFFgmRrzxa0WoLnsluSkIcKWMTyFnEBtX4aTYW235Qy9c4i8LN9SaQF70QKBgQDZ433ZEnokQZmnfoqg3ero7BPYBeWSzh8u"
    "sG21hi9RWxsEbRFkc4dCl7sk02cYEw1WJ2gX4WZcXCbL1ipcaRukhVlOdNyH1tzQGqw+nH7/fWsehN2YeIAogGpEXw6Ah5tK"
    "gFKzPbk2Q03p+E+DeVv3XXSb827nl3+rGGR84H53MwKBgC9zIr3ctgrw6n6LTZZVHfb3iS29OP/POVGk5KJr1anotJQX0G+w"
    "U67wtsHUZ0ip6SIkVhyYHdZlOGblsDiL+IC5Cop9zSYv66cYHr2tFzHUM+TLkTCerXC0qkfzh5TkpH70P0ppqipqXOkghTcA"
    "+HKox8X/ZHzm3kbQDBmE7BWxAoGAE7f1zK5SZXOWX0UhcJuExd2Pki4+b4G96rDGzPW+1IMFN+pS959I72rh4dxL6S7YNyLL"
    "1dVtORCR5kKUhNZyTPpQcbw7tQNp6l9vlR7+k0qbZiCqGUFWf9PXSia8Hj+nex+P3G7KkzGWHIV/VKun+gP4KKDoOYdJY4eK"
    "mI6Mg2cCgYARYAoGxO6wKnH/8YGkA462Mtsbt+Jtpbyw5KcqLXplLxsUWpYy8iQEqQOpq6jzDyX8zBZO9W1JlncoZjLNF3ER"
    "F0gmD2rAyzlkcQVa7AINHFk26CVtW4447trnQy3P+WyP8AaFHvOfTu5ITAQ6qjMXprGplGh6wDK/YVkZTpBiWg=="
)

comptime _K2_PKCS8 = (
    "MIIEvgIBADANBgkqhkiG9w0BAQEFAASCBKgwggSkAgEAAoIBAQCqyYOVF4UWE2z1HDpgX+vb6WaVTKC47g3a1ZHu7d1r8awH"
    "+WZXIvaaVUecRC7tGpUT9KCvV7ZoEhEDCzEjR+uh5yC0VG0D53GLh1yC21nEqzc5EIWZ0ZDt7zrk02v7YotDfzz2nLoW8fJg"
    "ABbUH4U7D9c6UvwBw1a/So3VGxZotmKcc9EIcLnHpyE61uR8blIhPh82nv5zTdNW9gWFD72fU0axA36mLdDE585Sm5sakY4l"
    "2KljjNZM9Wsc4g/igT10ipr+htdW6N7huVDW2J1648Eu9LWcy+slL81qKclKsunW3hu4L6zb+mdipar1R/x/6OtnB5bVU6Gg"
    "pe9Ka201AgMBAAECggEABhDZhePA9qjCokNaEMQ3ZKckh+xMemT8xFH440CQMF5JWuXRFwqHMbISX2AjPolG1DTzDryRyPPN"
    "+4qxOGyR15KVnHIHMS/43hjKVgd5EmghB6Yo6JlYiWrexPPRY6tQq5lgTpirGgIxNpb/jecqBzqnzUrXPS91QZ63Qji6Z1uh"
    "bd/8x62OGS6BFjga3w8D+Z/0LHPKLTm43cv+pr/jamOtSpxFno5L+Skmw9fSH3DX2pOzAGTTd9thcpPsqMOyD5AbpUHd1y/R"
    "HQIvSnKtjIesvbi2GzlRN4/vM6YewYK9F5zVjPsW/20A/55d/OfilZUe0UtIK6qRMVwdUg8hnQKBgQDcgvKUvLKXL/NaWMNS"
    "+zO+ee/VWyGVrS+G4Nuv40NrekfP5B6mO2mQrIi3R1/Nh6mKyxinEsqVgmSO2gC9QHq8oeai0egHAKCrCEnEeUkXKlvebwTQ"
    "sVRsYXXwz+ArXwuJk0xzcSFZ5E5ncUxSDv2q2yMNpXJ/9OG9Dd18st44EwKBgQDGRe2a6qpmVVqW0KRB3DuGtx1CTB1mUOOr"
    "IohEPxXhWLnR1VZSJhL5uukDzDkhbJmQYLOXQbXXIk+boigNKK1Kdq1xClK7i3DTc5jLiQG463hP2CgTtKZDGDY0DAvWDTeR"
    "kf5pNIuYYeCGMr9qpl5Re3PQEqoU1FbQ99J0VSV+lwKBgQDI438N486rj6Kax0zCt1lPiRTmgYxaKJmovgdF+Lv+GTt8+Gy3"
    "sl6cz6IJnrt3qcTaTeZapvLqPA1SWubbgveOC8zqvmIspvS4e+eAV6IvuYZSYT+4xCSOTEe/KBIoUQFYx1mZvhHNLAIFmSEX"
    "jNKqKdOIZham3bgdnJkQNn/eAwKBgQCbOOWicXLDuLC5/0+IzAzCE5tRattdXZhPQzKhEy5jBB49eyIgH/SdE8oWkgxr8WRr"
    "lnkiwmvEp/Tg59spKh44fJ6eL7HDZ5AFyqrlNTZm+dlv0M7XVocPYeYVaxTdF+3YBg7BeESNIJsxFIusx+BxNA/f5qzGr9Hj"
    "uRBGyN4YswKBgGoa+L6kwDmK+BzfZvS+GvuZUdOQbcoDnn1Vo7jU7HiJz/+KyDTylQvQZD8BdJP9nbpAoH9I4NwsNtyuxfcz"
    "ykKl0557mATuVamaH22ddLgcL7xsEm/sSCow3faAgMghkYXVJiQu/ZDFXTmp0xlq0xHHWBaXCtUEKD8BwplF+HzL"
)

comptime _K3_PKCS8 = (
    "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQDA3lKwgosK9xDB+OUysKTmhBNs0OCERPNTRBjS76xbJxYe"
    "iUAlNit3wKytd4mVb2gs7U+HIeqy8Y/eJ4YRPRJJwWAh3VPMV/rZ1E/eNaqQ1Yafa48t76w60+oifBrl7jkuO3i/aR6vWzpV"
    "EziJpAOwBndZbFYdKDQLUqxR7WbepVf2WKqXa0eVHDKW7lXZCFXQW/+aiopAN8oj5s8QuUSsm/zVdON8nGPD6oFmjKyHyJs7"
    "Bp21BUWC8SC+cgdZzQ3pkCop5N0vA37/bj0JKjb6Ku8lQ79Jz9ykoRvzUomFP5H15T4mGBj0hsKqzEwKTiCa4FJ5WvoW5xOG"
    "aW3F/+A/AgMBAAECggEAB0ec+WVEAvBGZVE+ssYbbfP9mQrdSUDM/7np8fRH83zV3JCI/PPpehtUqTYs2ZjF5tmM5JMxfPrv"
    "LORzBALjxig9YlSB+DbjP1uV1Cj/EiPCcWapldieY0Niaqt33HE8c/PyCnouRVIn29QzkHEXY9/VRhPNFaFR2DzmR4Vdb6Pf"
    "GsQzOMMQpFePUvK3sgkJ3UTZee4YqVBwg8FKmbbsjodmE0GcN5TF5QyMiNu6oFYVO3Tm9bltHAmbDYIgk5MD/BOwAD1ntdzV"
    "3RKJbaVDQAbXdS+bDWZQC9343u8YP3QA7JJIMwrRZ5olKRnlfVZYdD/hxDrw2VLxBZp64uVEAQKBgQD+ug3ZzPoFP0A0ZSNu"
    "XfLfXULDnNKHrL+Bv0oK3e3+dTSGiHz30PR6r4nJ9+036y2kndpwgGY/nv7LJhkmuaKaXYDGonJA7DVGmbvvBCGNmImYNDWJ"
    "ye+5+87OxK/ezFroEYOEWpZCCqT8Qm7/5F609eJEjj2iqli1Mfjl1QLCPwKBgQDB1R2XdhF9LdtWa0KBtOSx2whA+z6okPDv"
    "eZJqQ9DM2Dt8PDxQI71r8ammsY2+OI98cJbDRTVpS+FRcZa4o+8GUiyQn7D8TnpaSFU3ISVof2QyIXt4SNmalfwAKSdtBRra"
    "eRNfe8iUmhponsKExH/GuSNgzWijvOLZfuM3Yx9iAQKBgD+UZPymIwnIPdhWHj/gB00lVBLLQ+lFfw99lZecyVioHJIv4zFf"
    "4IX25qeY0IcSlnPuSqWmBt9+ag5+1exKjYGGMSxjQ61cx/d1S+le2JklJ8Lr1SktVD7R0U7e3R75Vv9xz6frjHGzgnbMhjQs"
    "5k64yN9fuZauejHP5VZIksW1AoGBAIZsT+tcXGCdzsEt/Z+KXhfiOOUn2Jp6ejz56Mp9YW7OfuJ3u7QwNQuJOwh5lj1XaFr6"
    "kfO2KYZus0ISLl66gee2UWWy+cDghAXcqAxlllXUEx6ZDdGrZA3K+kr6P3dh1O+yi/bqF37HKI1pnKkKxTqB5sEZcvoq4n/H"
    "ebhNq9QBAoGAU3dG3dTzbGoaFDQiIP1C4QF4TvFxRE6DQWS+wNApycDiOu9x0bqAo8o8Z+WKyRHk/mPotf0KfWIEdAlgUPOo"
    "nrZSpi+ixiNVsySTGkInRwnZ4UzOr9xzAg7EQ6HXl35yi8gZHwPohs32T0VX1qso3SE3AMxsNFMmhPach9lzs+s="
)

struct TestKey(Copyable, Movable):
    """An RSA signing key and what publishes it."""

    var kid: String
    """The key's name in a JWKS and in a token's header: `k1`, `k2` or `k3`."""
    var n: List[UInt8]
    """The modulus, big-endian, with no leading zero byte (a JWK's `n` decoded)."""
    var e: List[UInt8]
    """The public exponent, big-endian, with no leading zero byte (a JWK's `e` decoded)."""
    var pkcs8: List[UInt8]
    """The private key as PKCS#8 DER."""

    def __init__(out self, var kid: String, var n: List[UInt8], var e: List[UInt8], var pkcs8: List[UInt8]):
        self.kid = kid^
        self.n = n^
        self.e = e^
        self.pkcs8 = pkcs8^


def _integer(der: List[UInt8], pos: Int) raises -> List[UInt8]:
    """The positive INTEGER at `pos` of `der`, as big-endian bytes without the sign byte."""
    var tlv = der_expect_tag(Span(der), pos, ASN1_CLASS_UNIVERSAL, ASN1_TAG_INTEGER)
    return der_parse_integer_to_bytes(Span(der)[tlv.value_pos : tlv.value_pos + tlv.value_len])


def _load(var kid: String, base64_der: String) raises -> TestKey:
    """The key whose PKCS#8 DER is `base64_der`, its `n` and `e` read from the DER:
    PrivateKeyInfo { version, algorithm, OCTET STRING { RSAPrivateKey { version, n, e, ... } } }."""
    var der = base64_decode(base64_der)
    var info = der_expect_tag(Span(der), 0, ASN1_CLASS_UNIVERSAL, ASN1_TAG_SEQUENCE)
    var version = der_expect_tag(Span(der), info.value_pos, ASN1_CLASS_UNIVERSAL, ASN1_TAG_INTEGER)
    var algorithm = der_expect_tag(Span(der), version.end_pos, ASN1_CLASS_UNIVERSAL, ASN1_TAG_SEQUENCE)
    var wrapped = der_expect_tag(Span(der), algorithm.end_pos, ASN1_CLASS_UNIVERSAL, ASN1_TAG_OCTET_STRING)
    var rsa_key = der_expect_tag(Span(der), wrapped.value_pos, ASN1_CLASS_UNIVERSAL, ASN1_TAG_SEQUENCE)
    var inner_version = der_expect_tag(Span(der), rsa_key.value_pos, ASN1_CLASS_UNIVERSAL, ASN1_TAG_INTEGER)
    var n_tlv = der_expect_tag(Span(der), inner_version.end_pos, ASN1_CLASS_UNIVERSAL, ASN1_TAG_INTEGER)
    var n = _integer(der, inner_version.end_pos)
    var e = _integer(der, n_tlv.end_pos)
    return TestKey(kid^, n^, e^, der^)


def test_keys() raises -> List[TestKey]:
    """The three keys: `k1` (the issuer's), `k2` (a second one, for a forged signature) and `k3` (one for a rotation)."""
    var out = List[TestKey]()
    out.append(_load("k1", _K1_PKCS8))
    out.append(_load("k2", _K2_PKCS8))
    out.append(_load("k3", _K3_PKCS8))
    return out^


def jwk(key: TestKey) raises -> JsonValue:
    """The JWK that publishes `key`: `{"kty": "RSA", "kid", "use": "sig", "alg": "RS256", "n", "e"}`."""
    var out = JsonValue.empty_object()
    out.set_member("kty", JsonValue.from_string("RSA"))
    out.set_member("kid", JsonValue.from_string(key.kid))
    out.set_member("use", JsonValue.from_string("sig"))
    out.set_member("alg", JsonValue.from_string("RS256"))
    out.set_member("n", JsonValue.from_string(base64_url_encode_nopad(Span(key.n))))
    out.set_member("e", JsonValue.from_string(base64_url_encode_nopad(Span(key.e))))
    return out^


def jwks_of(keys: List[TestKey]) raises -> String:
    """The JWKS document `{"keys": [...]}` publishing `keys`, in order."""
    var list = JsonValue.empty_array()
    for i in range(len(keys)):
        list.push(jwk(keys[i]))
    var out = JsonValue.empty_object()
    out.set_member("keys", list^)
    return out.serialize()


def config_text(issuer: String) -> String:
    """The allow-list text for `issuer`: repository 4242, `WORKFLOW`, ref `refs/heads/main`, environment `canary`."""
    var text = String('\n[remote_operator]\nissuer = "') + issuer + '"\n'
    text += 'audience = "' + AUDIENCE + '"\nrepository_id = "4242"\nrepository = "example-org/example-repo"\n'
    text += 'job_workflow_ref = ["' + WORKFLOW + '"]\nrefs = ["refs/heads/main"]\nenvironments = ["canary"]\n'
    return text^


def good_claims(issuer: String, jti: String = "jti-0") raises -> JsonValue:
    """The claims of a token CI would send, valid at `NOW` for `issuer` and for `config_text(issuer)`, with `jti` as its id."""
    var out = JsonValue.empty_object()
    out.set_member("iss", JsonValue.from_string(issuer))
    out.set_member("aud", JsonValue.from_string(AUDIENCE))
    out.set_member("sub", JsonValue.from_string("repo:example-org/example-repo:environment:canary"))
    out.set_member("exp", JsonValue.from_u64(NOW + 300))
    out.set_member("iat", JsonValue.from_u64(NOW))
    out.set_member("nbf", JsonValue.from_u64(NOW))
    out.set_member("jti", JsonValue.from_string(jti))
    out.set_member("repository_id", JsonValue.from_string("4242"))
    out.set_member("repository", JsonValue.from_string("example-org/example-repo"))
    out.set_member("job_workflow_ref", JsonValue.from_string(WORKFLOW))
    out.set_member("workflow_ref", JsonValue.from_string(WORKFLOW_REF))
    out.set_member("ref", JsonValue.from_string("refs/heads/main"))
    out.set_member("environment", JsonValue.from_string("canary"))
    out.set_member("event_name", JsonValue.from_string("push"))
    out.set_member("runner_environment", JsonValue.from_string("github-hosted"))
    out.set_member("sha", JsonValue.from_string("0123456789abcdef0123456789abcdef01234567"))
    return out^


def with_member(object: JsonValue, name: String, var value: JsonValue) raises -> JsonValue:
    """`object` with `name` set to `value`: in its place if it has the member, else added at the end."""
    var out = JsonValue.empty_object()
    var placed = False
    for i in range(object.num_members()):
        if object.key_at(i) == name:
            out.set_member(name, value.copy())
            placed = True
        else:
            out.set_member(object.key_at(i), object.value_at(i))
    if not placed:
        out.set_member(name, value^)
    return out^


def without_member(object: JsonValue, name: String) raises -> JsonValue:
    """`object` without the member `name` (unchanged when it has none)."""
    var out = JsonValue.empty_object()
    for i in range(object.num_members()):
        if object.key_at(i) != name:
            out.set_member(object.key_at(i), object.value_at(i))
    return out^


def rs256_header(kid: String) raises -> JsonValue:
    """The header of a token `kid` signed: `{"alg": "RS256", "typ": "JWT", "kid": kid}`."""
    var out = JsonValue.empty_object()
    out.set_member("alg", JsonValue.from_string("RS256"))
    out.set_member("typ", JsonValue.from_string("JWT"))
    out.set_member("kid", JsonValue.from_string(kid))
    return out^


def _segment(value: JsonValue) -> String:
    var text = value.serialize()
    return base64_url_encode_nopad(text.as_bytes())


def mint_with(key: TestKey, header: JsonValue, claims: JsonValue) raises -> String:
    """`claims` under `header`, signed by `key` as RS256 whatever the header says."""
    var signing_input = _segment(header) + "." + _segment(claims)
    var signature = rsa_sha256_sign(Span(key.pkcs8), signing_input.as_bytes())
    return signing_input + "." + base64_url_encode_nopad(Span(signature))


def mint(key: TestKey, claims: JsonValue) raises -> String:
    """`claims` signed by `key` under its own `kid`."""
    return mint_with(key, rs256_header(key.kid), claims)


def mint_raw(header: JsonValue, claims: JsonValue, signature: List[UInt8]) -> String:
    """A token whose header and signature are whatever the caller makes them: nothing is signed."""
    return _segment(header) + "." + _segment(claims) + "." + base64_url_encode_nopad(Span(signature))


def token_parts(token: String) -> List[String]:
    """`token` split at each `.`, as a compact JWS is read: the parts between the dots, empty ones kept."""
    var out = List[String]()
    var current = String()
    for c in token.codepoints():
        if Int(c.to_u32()) == 46:
            out.append(current^)
            current = String()
        else:
            current += chr(Int(c.to_u32()))
    out.append(current^)
    return out^
