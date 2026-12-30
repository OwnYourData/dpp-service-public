# DPP Service — Examples

End-to-end command-line walkthrough of a Digital Product Passport (DPP)
lifecycle against the DPP Service. Each step is a self-contained section using
`curl` and `jq`.

The service implements the REST/HTTPS mappings of **EN 18222:2026**; the payload
model follows **EN 18223:2026**; identifiers may be W3C DIDs (**EN 18219:2026**,
`did:oyd`). All paths are prefixed with `/dpp/v1`.

## Prerequisites

- `curl` and `jq` installed.
- Reading public DPP data needs no token; **creating, updating and deleting**
  require a bearer token.

> The hosted instance runs `DPP_AUTH_MODE=did`: the bearer token has to be a
> self-issued JWT, signed with the document key of the issuer's `did:oyd`
> (EdDSA for an Ed25519 key, ES256 for a P-256 key), and only the DID that
> created a passport may update or delete it.
> *Issuing a token* below shows how to mint the DID and sign the token; keep
> that snippet as `mint_token.rb`. The unsigned token in the setup block is the
> fallback for your own instance running `permissive`, where the signature is
> not checked.

## Issuing a token

In DID mode the economic operator issues the token **itself** and signs it with
the key of its own `did:oyd`. There is no central identity provider: the service
resolves the DID, takes the public key from the DID document and verifies the
signature with it. Once the DID is revoked its tokens stop working on their own,
as soon as the cached public key expires (`DID_AUTH_CACHE_TTL`, five minutes by
default).

**Step 1 — create a `did:oyd`.** Most easily over the REST API of the registrar;
this needs neither Docker nor a local Ruby installation:

```bash
curl -sS -X POST https://oydid.ownyourdata.eu/1.0/create \
  -H "Content-Type: application/json" \
  -d '{"didDocument": {"service": [{"type": "DigitalProductPassport",
        "serviceEndpoint": "https://dpp-service.ownyourdata.eu/dpp/v1/dppsByProductId/https%3A%2F%2Fid.lumina.example%2F01%2F09520123456788"}]},
       "options": {"key_type": "ed25519"}}' | jq .
```

The response contains the identifier and — once only — the private keys:

```json
{
  "didState": {
    "state": "finished",
    "did": "did:oyd:zQmPPwHJK1NHBz3BS89StWsfrH4pzkyqwJiK94zVj25wXUS",
    "secret": {
      "documentKey": "z1S5Vc8QZXjHQvAZ…",
      "revocationKey": "z1S5SvGY6ctRcNZz…",
      "revocationLog": { "ts": 1786960055, "op": 1, "doc": "zQm…", "sig": "zUW6…" }
    }
  }
}
```

> ⚠️ `documentKey` and `revocationKey` are delivered in this response only and are
> stored nowhere. The `documentKey` signs the tokens, the `revocationKey` revokes
> the DID — keep both safe.

Alternatively with the CLI, which stores the keys as files in the working
directory (`<first-10-characters>_private_key.enc`, `…_revocation_key.enc`):

```bash
echo '{"service":[{
        "type": "DigitalProductPassport",
        "serviceEndpoint": "https://dpp-service.ownyourdata.eu/dpp/v1/dppsByProductId/https%3A%2F%2Fid.lumina.example%2F01%2F09520123456788"
      }]}' | \
oydid create
```

**Step 2 — sign the token.** Runnable anywhere the [`oydid` gem](https://rubygems.org/gems/oydid) is installed
(`gem install oydid`; the method itself is specified in
[the OYD DID Method](https://ownyourdata.github.io/oydid/));
`doc_key` is the `documentKey` from step 1 (or the content of the
`_private_key.enc` file). For a write, the method, the URL and the body of the
request follow on the command line, as in
`ruby mint_token.rb PATCH "$BASE/dpps/$ENC" "$BODY"`; for a read, nothing:

```ruby
require "oydid"
require "jwt"
require "jwt/eddsa"
require "securerandom"
require "digest"
require "base64"
require "uri"

did     = "did:oyd:zQmPPwHJK1NHBz3BS89StWsfrH4pzkyqwJiK94zVj25wXUS"
doc_key = "z1S5Vc8QZXjHQvAZ…"
http_method, url, body = ARGV

_code, _len, digest = Oydid.multi_decode(doc_key).first.unpack("SCa*")
signing_key = Ed25519::SigningKey.new(digest)

now = Time.now.to_i
claims = { "iss" => did, "sub" => did,
           "aud" => "https://dpp-service.ownyourdata.eu",
           "iat" => now, "exp" => now + 600,
           "jti" => SecureRandom.hex(8) }

# The request this token is for: method, request-target, body bytes.
if http_method
  b64 = ->(bytes) { Base64.urlsafe_encode64(bytes, padding: false) }
  target = URI(url).request_uri
  claims["rqh"] = b64.(Digest::SHA256.digest(
    [http_method.upcase, target, b64.(Digest::SHA256.digest(body.to_s))].join("\n")))
end

puts JWT.encode(claims, signing_key, "EdDSA", { "kid" => "#{did}#key-doc" })
```

`require "jwt/eddsa"` is not optional — without this line the `jwt` gem does not
know the EdDSA algorithm and aborts with "Unsupported signing method".

**Variant — a P-256 document key (ES256).** A `did:oyd` can also have a P-256
document key, typically because the private key lives in a secure element or an
HSM and never leaves it. Its tokens are signed with ES256, with the same claims
and the same `kid`. The algorithm has to match the key: the service accepts
`EdDSA` only for an Ed25519 document key and `ES256` only for a P-256 one, and
refuses every other combination, `none` and HMAC algorithms with `401`.

The signature is formed as for any JWS (RFC 7515, RFC 7518 3.4):

- signing input: `BASE64URL(header) "." BASE64URL(payload)`, both without
  padding, header `{"alg":"ES256","kid":"<did>#key-doc","typ":"JWT"}`;
- ECDSA over SHA-256 of the signing input with the P-256 document key;
- signature: `r || s`, each as 32 bytes big-endian (64 bytes together),
  Base64url without padding, appended after a second `"."`.

A DER-encoded ECDSA signature, as many HSMs and `openssl dgst -sign` return it,
is refused; convert it to `r || s` first. With the key at hand as an
`OpenSSL::PKey::EC`, the `jwt` gem does all of this:

```ruby
puts JWT.encode(claims, ec_key, "ES256", { "kid" => "#{did}#key-doc", "typ" => "JWT" })
```

When the secure element only signs a digest and returns DER:

```ruby
input = [header, claims].map { |part| b64.(JSON.generate(part)) }.join(".")
der   = secure_element_sign(Digest::SHA256.digest(input))
r_s   = OpenSSL::ASN1.decode(der).value.map { |n| n.value.to_s(2).rjust(32, "\x00".b) }.join
puts "#{input}.#{b64.(r_s)}"
```

**Step 3 — use it.** The result goes onto the call as
`Authorization: Bearer …`, nothing else changes. Each token is accepted once:
the service records its `jti` until it expires and refuses it after that, so
mint a fresh one for every call. Its `exp` may lie at most 15 minutes ahead.
The service allows for clocks that differ by up to 60 seconds: `iat` may lie
up to 60 s ahead of the service's clock, and `exp` up to 15 minutes plus 60 s.
A token whose `exp` has passed is refused.

The token of a write names the one request it is for. Its `rqh` claim is the
hash over the method, the request-target (path and query, exactly as sent) and
the bytes of the body (docs/Integrity.md section 11); a token minted for another
body, path or method is refused with `401`. That makes every change a signed
statement of the operator, which the service keeps in its write log. Send the
body exactly as it was hashed: `--data-binary` passes it unchanged, whereas
`-d @file` drops the line breaks.

## Setup

```bash
BASE="https://dpp-service.ownyourdata.eu/dpp/v1"

# A token is accepted once: auth mints a fresh one for every call.
# For a write it takes method, URL and body: auth PATCH "$BASE/dpps/$ENC" "$BODY"
auth() { printf 'Authorization: Bearer %s' "$(ruby mint_token.rb "$@")"; }
# permissive instances only — an unsigned token, built on the spot:
# b64() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
# auth() { printf 'Authorization: Bearer %s.%s.' "$(printf '{"alg":"none"}' | b64)" "$(printf '{"sub":"did:oyd:zQmPPwHJK1NHBz3BS89StWsfrH4pzkyqwJiK94zVj25wXUS","scope":"dpp:write"}' | b64)"; }

# Reusable header array
JSON=(-H "Content-Type: application/json")

# Identifiers (URLs / DIDs) must be percent-encoded into a single path segment.
# Helper: encode a string for use in a URL path.
enc() { printf %s "$1" | jq -sRr @uri; }
```

---

## 1. Health check

```bash
curl -sS "https://dpp-service.ownyourdata.eu/up" | jq .
```

Expected:

```json
{ "status": "ok" }
```

---

## 2a. Create a DPP — the service mints the identifier

Three ways to get a passport identifier, side by side. **2a** lets the service
mint it, **2b** has the economic operator mint it and keep the key, **2c**
supplies an identifier that is not a DID at all. They are alternatives, not a
sequence — from step 3 onwards everything is the same, whichever you chose.

If the request omits `digitalProductPassportId`, the service mints a `did:oyd`,
keeps its keys, and returns the DID as the DPP identifier. This is standard-
conformant: `CreateDPP` returns the assigned DPP ID.

Save the request body as `create-dpp.json`:

```json
{
  "uniqueProductIdentifier": "https://id.lumina.example/01/09520123456788",
  "granularity": "model",
  "dppSchemaVersion": "EN 18223:2026",
  "economicOperatorId": "did:oyd:zQmPPwHJK1NHBz3BS89StWsfrH4pzkyqwJiK94zVj25wXUS",
  "elements": [
    {
      "elementId": "EnergyPerformance",
      "objectType": "DataElementCollection",
      "elements": [
        {
          "objectType": "SingleValuedDataElement",
          "elementId": "LuminousFlux",
          "value": 806,
          "valueDataType": "xsd:integer",
          "unitOfMeasure": "lm"
        },
        {
          "objectType": "SingleValuedDataElement",
          "elementId": "EnergyEfficiencyClass",
          "value": "E",
          "valueDataType": "xsd:string"
        }
      ]
    }
  ]
}
```

Create the DPP and capture the minted DID:

```bash
BODY=$(cat create-dpp.json)
RESP=$(curl -sS -X POST "$BASE/dpps" "${JSON[@]}" -H "$(auth POST "$BASE/dpps" "$BODY")" \
  --data-binary "$BODY")
echo "$RESP" | jq .

DID=$(echo "$RESP" | jq -r '.digitalProductPassportId')
ENC=$(enc "$DID")
echo "DID = $DID"
```

Expected response (`201 Created`) — note the DID has **no** `@location` suffix
when the default repository is used. The passport comes back in the compressed
representation (section 3):

```json
{
  "digitalProductPassportId": "did:oyd:zQmExampleHash123",
  "uniqueProductIdentifier": "https://id.lumina.example/01/09520123456788",
  "granularity": "model",
  "dppSchemaVersion": "EN 18223:2026",
  "dppStatus": "Active",
  "lastUpdated": "2026-08-03T09:14:02Z",
  "economicOperatorId": "did:oyd:zQmPPwHJK1NHBz3BS89StWsfrH4pzkyqwJiK94zVj25wXUS",
  "EnergyPerformance": { "LuminousFlux": 806, "EnergyEfficiencyClass": "E" }
}
```

---

## 2b. Create a DPP — the operator mints the identifier and keeps the key

Here the economic operator mints the passport DID **before** creating the
passport and keeps both keys. The service stores the identifier and holds no key
material for it, so it can neither update the DID document nor revoke it. That
is the point: the identifier belongs to the operator, not to whoever runs the
service.

Two things have to be right at this moment, because neither can be repaired
afterwards. The `serviceEndpoint` in the DID document has to name the host that
will serve this passport — this service, or the custodian's base URL when the
passport goes into a hosting pod. And the endpoint goes through the `uniqueProductIdentifier`,
percent-encoded, rather than through the DID: a `did:oyd` is the hash over its
own document, so an address containing the DID would be part of its own
computation.

```bash
PIDB="https://id.lumina.example/01/09520123456801"
ENDPOINT="https://dpp-service.ownyourdata.eu/dpp/v1/dppsByProductId/$(enc "$PIDB")"

RESPB=$(curl -sS -X POST https://oydid.ownyourdata.eu/1.0/create \
  -H "Content-Type: application/json" \
  -d "{\"didDocument\":{\"service\":[{\"type\":\"DigitalProductPassport\",\"serviceEndpoint\":\"$ENDPOINT\"}]},\"options\":{\"key_type\":\"ed25519\"}}")

DIDB=$(echo "$RESPB" | jq -r '.didState.did')
echo "$RESPB" | jq '.didState.secret'
echo "DIDB = $DIDB"
```

> ⚠️ `documentKey` and `revocationKey` come back in that one answer and are
> stored nowhere. They are what makes this variant what it is — keep them, and
> the passport identifier stays yours. The same `documentKey` can sign the
> bearer token; see *Issuing a token* above.

Then create the passport with it; nothing else changes:

```bash
BODY="{
  \"digitalProductPassportId\": \"$DIDB\",
  \"uniqueProductIdentifier\": \"$PIDB\",
  \"granularity\": \"model\",
  \"dppSchemaVersion\": \"EN 18223:2026\",
  \"economicOperatorId\": \"did:oyd:zQmPPwHJK1NHBz3BS89StWsfrH4pzkyqwJiK94zVj25wXUS\"
}"
curl -sS -X POST "$BASE/dpps" "${JSON[@]}" -H "$(auth POST "$BASE/dpps" "$BODY")" \
  --data-binary "$BODY" | jq -c '{digitalProductPassportId, uniqueProductIdentifier, dppStatus}'
```

Expected (`201 Created`) — the identifier comes back exactly as supplied:

```json
{"digitalProductPassportId":"did:oyd:zQmExampleHashB456","uniqueProductIdentifier":"https://id.lumina.example/01/09520123456801","dppStatus":"Active"}
```

A supplied `did:oyd` is resolved before anything is created, and refused with
`400 ClientErrorBadRequest` in two cases:

| What is wrong | What the answer says |
|---|---|
| the DID does not resolve | `did:oyd:… does not resolve` |
| its `serviceEndpoint` names a different host | `digitalProductPassportId resolves to other.example, but this passport is served from dpp-service.ownyourdata.eu` |

Only the host is compared, never the path — the path carries the `uniqueProductIdentifier`,
and what is being checked is where a reader is sent.

The consequence shows up at deletion: the service cannot revoke a DID it holds
no key for, so the identifier stays valid until you revoke it yourself with
`oydid revoke "$DIDB"`. See step 12.

---

## 2c. Create a DPP — an identifier that is not a DID

`digitalProductPassportId` may also be an ordinary URL. The service stores it
as-is, mints nothing, and resolves nothing: the check in 2b applies to
`did:oyd`, which the service can resolve, not to identifiers in general.

```bash
BODY='{
  "digitalProductPassportId": "https://dpp-service.ownyourdata.eu/01/09520123456788/0001",
  "uniqueProductIdentifier": "https://id.lumina.example/01/09520123456788",
  "granularity": "model",
  "dppSchemaVersion": "EN 18223:2026",
  "economicOperatorId": "did:oyd:zQmPPwHJK1NHBz3BS89StWsfrH4pzkyqwJiK94zVj25wXUS"
}'
curl -sS -X POST "$BASE/dpps" "${JSON[@]}" -H "$(auth POST "$BASE/dpps" "$BODY")" \
  --data-binary "$BODY" | jq '.digitalProductPassportId'
```

Whatever you supply here is what readers will use. It is not the string on the
data carrier — that is the `uniqueProductIdentifier`, and it stays the same in all three
variants.

---

## 3. Read a DPP by ID (ReadDPPById)

Public, no token required. The identifier is percent-encoded into the path.

```bash
curl -sS "$BASE/dpps/$ENC" | jq .
```

### Compressed and full representation

Without further parameters every method that returns a passport answers in the
compressed representation of EN 18223:2026 5.2 (EN 18222:2026 8.1): the header
attributes, then one member per data element, named by its `elementId`, without
`objectType`, `dictionaryReference`, `valueDataType` or units, which belong to the
data dictionary. `?representation=full` asks for the expanded form of
EN 18223:2026 Annex A, with `elements`, as the passport was submitted:

```bash
curl -sS "$BASE/dpps/$ENC" | jq '.EnergyPerformance'
curl -sS "$BASE/dpps/$ENC?representation=full" | jq '.elements[0].elementId'
```

```json
{ "LuminousFlux": 806, "EnergyEfficiencyClass": "E" }
"EnergyPerformance"
```

`compressed` and `full` are the only values; anything else, including `Full`, is
answered with `400` and the Result object. Request bodies are not affected: a
merge patch always applies to the full form.

### Passports that follow the EU semantic artefacts

`contentSpecificationIds` (EN 18223:2026 Table 1) says which specifications a
passport follows. A passport that names the core specification of the European
Commission's semantic artefacts for digital product passports, from major
version 2 on, is compressed the way those artefacts expect, so that the EU
registry can read it at its product identifier:

- a multilingual data element becomes an object keyed by language tag,
  `{ "en-GB": "…", "de-AT": "…" }`, instead of a list of language and value;
- `dppStatus` is given as a code of their vocabulary: `validStatus` for
  `Active`, `invalidStatus` for `Archived`.

The full representation is the same as for every other passport. Name the
three levels the artefacts have, core, product and subgroup, for example for a
battery of a light means of transport:

```json
"contentSpecificationIds": [
  "https://repository.product-passport.ec.europa.eu/semantics/core/2.0.0",
  "https://repository.product-passport.ec.europa.eu/semantics/products/batteries/2.0.0",
  "https://repository.product-passport.ec.europa.eu/semantics/products/batteries/subgroups/lmt/2.0.0"
]
```

CreateDPP and UpdateDPP refuse such identifiers with `400` unless there is
exactly one core, at most one product and one subgroup of that product (one is
required where the product has subgroups), all of the same major version, of a
release this service knows and that is valid at the time of the write; and,
where the subgroup fixes a category element such as `batteryCategory`, a
passport that carries it has to carry the category of the subgroup. Other
values, such as `"EN 18223:2026"`, are not checked.

### What the response headers say about the content

Every read carries the state of the payload commitment (EN 18246:2026;
docs/Integrity.md section 6):

```bash
curl -sS -D - -o /dev/null "$BASE/dpps/$ENC" | grep -i 'x-dpp'
```

```
x-dpp-payload-hash: zQmUEkrLW24kZmP8uXVYaiZrzApAS6rxGqRTs2XtBAzLPg5
x-dpp-commit-state: committed
```

| `x-dpp-commit-state` | What it means |
|---|---|
| `committed` | the DID document commits to exactly these bytes |
| `pending` | the hash is known, the log entry is not written yet — the normal state while a passport whose key the holder keeps is waiting to be attested |
| `stale` | the document commits to different bytes than the ones delivered |

Both headers are **omitted entirely** for a passport that has never been through
a commitment, so nothing is asserted about passports predating this.

They live in headers and not in the document on purpose: a reader of the DPP
document must find exactly the attributes of EN 18223:2026 Table 1 there, and a
proprietary field would break conformance for every reader — the same reason the
storage configuration arrives in `X-DPP-Storage`.

Two things this is *not*. It is not a verification: the service is telling you
what it believes about content it serves, which is worth exactly as much as your
trust in the service. The check that needs nobody's cooperation is
`bundle exec ruby bin/verify_dpp <carrier URL>`. And it is not visible on the
carrier link: a passport held at a custodian is served there directly, out of
the pod, and the custodian does not set these headers.

---

## 4. Read a DPP by Product ID (ReadDPPByProductId)

Returns the current active DPP for a product.

```bash
PID="https://id.lumina.example/01/09520123456788"
PENC=$(enc "$PID")

curl -sS "$BASE/dppsByProductId/$PENC" | jq '.digitalProductPassportId'
```

---

## 5. Resolve several Product IDs to DPP IDs (ReadDPPIdsByProductIds)

Send an array of product identifiers in the body; get the matching DPP IDs back
(with cursor pagination via `?limit=` / `?cursor=`).

```bash
curl -sS -X POST "$BASE/dppsByProductIds?limit=100" "${JSON[@]}" -d '[
  "https://id.lumina.example/01/09520123456788"
]' | jq .
```

Expected:

```json
{
  "statusCode": "Success",
  "payload": [ "did:oyd:zQmExampleHash123" ],
  "nextCursor": null
}
```

---

## 6. Update a DPP (UpdateDPP, JSON Merge Patch)

RFC 7396 semantics: only the supplied fields change, `null` removes a field.
The previous version is archived automatically (EN 18221:2026 4.2).

```bash
BODY='{ "facilityId": "https://id.lumina.example/414/0952012345016" }'
curl -sS -X PATCH "$BASE/dpps/$ENC" \
  -H "Content-Type: application/merge-patch+json" -H "$(auth PATCH "$BASE/dpps/$ENC" "$BODY")" \
  --data-binary "$BODY" | jq '{ facilityId, lastUpdated }'
```

### Attaching an access policy

An access policy says which access class (public, legitimate interest,
authority) each attribute of a passport belongs to
([AccessClasses.md](AccessClasses.md)). It is registered once per product type
and named by its `id`; nothing of it goes into the passport.

```bash
BODY='{ "id": "https://dpp.example.org/access-policies/lumina-lamp/1",
        "scheme": "https://w3id.org/soya/dpp-access/v1",
        "rules": [
          { "path": "EnergyPerformance", "accessClass": "public" },
          { "path": "EnergyPerformance/LuminousFlux", "accessClass": "legitimateInterest" },
          { "path": "SubstancesOfConcern", "accessClass": "public" } ] }'
# Expect 201, and 200 when the same policy is registered again.
curl -sS -o /dev/null -w "register: %{http_code}\n" \
  -X PUT "$BASE/access-policies" "${JSON[@]}" -H "$(auth PUT "$BASE/access-policies" "$BODY")" \
  --data-binary "$BODY"
```

A different policy under the same `id` is refused with `409`: a new version of
a policy gets a new `id`. A new passport names its policy in `CreateDPP` with
the header `X-DPP-Access-Policy`; for the passport that exists already,
`UpdateDPP` takes the same header, here with an empty merge patch:

```bash
curl -sS -D - -o /dev/null -X PATCH "$BASE/dpps/$ENC" \
  -H "Content-Type: application/merge-patch+json" -H "$(auth PATCH "$BASE/dpps/$ENC" '{}')" \
  -H "X-DPP-Access-Policy: https://dpp.example.org/access-policies/lumina-lamp/1" \
  --data-binary '{}' | grep -i '^x-dpp-access-policy'
```

```http
x-dpp-access-policy: "https://dpp.example.org/access-policies/lumina-lamp/1";unclassified=0;unused-rules=1
```

The counts say how well the policy fits the passport: no attribute is left to
the default, and one rule reaches nothing. Which ones:

```bash
curl -sS "$BASE/dpps/$ENC/access-policy" -H "$(auth)" | jq .
```

```json
{ "policy": "https://dpp.example.org/access-policies/lumina-lamp/1",
  "unclassified": [], "unusedRules": ["SubstancesOfConcern"] }
```

An `id` you have not registered is refused with `400` before anything changes.
A policy can be replaced this way but not removed. The read paths answer as
before, without the header.

---

## 7. Read a Data Element Collection

Fetch a single collection instead of the whole DPP.

```bash
curl -sS "$BASE/dpps/$ENC/collections/EnergyPerformance" | jq .
```

```json
{ "LuminousFlux": 806, "EnergyEfficiencyClass": "E" }
```

---

## 8. Read a single Data Element

Address one element by its absolute ElementId path. The answer is the value
the path selects in the compressed passport, here a bare JSON number:

```bash
curl -sS "$BASE/dpps/$ENC/elements/EnergyPerformance/LuminousFlux"
```

```json
806
```

The element object, with its metadata, comes with `?representation=full`:

```bash
curl -sS "$BASE/dpps/$ENC/elements/EnergyPerformance/LuminousFlux?representation=full" \
  | jq '{ value, unitOfMeasure }'
```

```json
{ "value": 806, "unitOfMeasure": "lm" }
```

---

## 9. Update a single Data Element (UpdateDataElement)

Merge patch on one element — e.g. reclassify the energy efficiency class.

```bash
URL="$BASE/dpps/$ENC/elements/EnergyPerformance/EnergyEfficiencyClass"
BODY='{ "value": "D" }'
curl -sS -X PATCH "$URL" \
  -H "Content-Type: application/merge-patch+json" -H "$(auth PATCH "$URL" "$BODY")" \
  --data-binary "$BODY"
```

The answer is the element after the patch, compressed: `"D"`.

---

## 10. Read a historical version by date (ReadDPPVersionByIdAndDate)

Returns the version that was current at the given instant (ISO 8601, UTC).

```bash
NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)
curl -sS "$BASE/dppsByIdAndDate/$ENC?date=$NOW" | jq '{ dppStatus, lastUpdated }'
```

---

## 11. Register a DPP at the EU Registry (RegisterProductDPP)

Client-facing registration method (EN 18222:2026 Clause 5). The service is not
connected to the EU DPP Registry: it checks the entry and then answers `502`.
Nothing is registered and no registration identifier is returned.

```bash
BODY='{
  "dppRegistryEntry": {
    "uniqueProductIdentifier": "https://id.lumina.example/01/09520123456788",
    "uniqueEconomicOperatorIdentifier": "did:oyd:zQmPPwHJK1NHBz3BS89StWsfrH4pzkyqwJiK94zVj25wXUS"
  }
}'
curl -sS -X POST "$BASE/registerDPP" "${JSON[@]}" -H "$(auth POST "$BASE/registerDPP" "$BODY")" \
  --data-binary "$BODY" | jq .
```

Expected (`502`):

```json
{
  "statusCode": "ServerErrorBadGateway",
  "message": [
    {
      "messageType": "Error",
      "text": "This service is not connected to the EU DPP Registry; the passport has not been registered",
      "code": "registryNotConnected",
      "correlationId": "…",
      "timestamp": "…"
    }
  ]
}
```

An entry without `uniqueProductIdentifier` or operator identifier is answered
with `400` instead.

---

## 12. Delete a DPP (DeleteDPPById)

Archives the final version (`dppStatus: "Archived"`) and removes the active
passport. For a service-minted DID (2a) the DID is **revoked** first; for one
you minted yourself (2b) the service holds no key and revokes nothing.

```bash
# Delete (expect 204)
curl -sS -o /dev/null -w "delete:      %{http_code}\n" -X DELETE "$BASE/dpps/$ENC" \
  -H "$(auth DELETE "$BASE/dpps/$ENC")"

# The active DPP is gone (expect 404)
curl -sS -o /dev/null -w "read active: %{http_code}\n" "$BASE/dpps/$ENC"

# The archived version is still retrievable by date
curl -sS "$BASE/dppsByIdAndDate/$ENC?date=$NOW" | jq '.dppStatus'
```

---

## 13. Renew the delegation (POST /dpps/{dppId}/delegation)

For a passport held in a hosting pod. The mandate in `X-DPP-Storage` is signed
by the economic operator for one service, one pod and one product, and it
expires (`docs/Delegation.md` §10). This replaces it without moving the
passport.

```bash
# The fresh mandate, signed by the holder for the same pod and collection,
# with a later exp than the one in place.
STORAGE_NEW='{"base_url":"https://dpp.go-data.at","collection_id":"4","delegation":"'"$DELEGATION_NEW"'"}'

# Expect 204 — no body, the passport is untouched.
curl -sS -o /dev/null -w "renew: %{http_code}\n" \
  -X POST "$BASE/dpps/$ENC/delegation" -H "$(auth POST "$BASE/dpps/$ENC/delegation")" \
  -H "X-DPP-Storage: $STORAGE_NEW"
```

A mandate naming a different custodian is refused with `400` and a pointer to
`POST /dpps/{dppId}/custody`: that is a handover, and it moves the document.

Which mandate the service holds is readable, so your own record can be checked
against it:

```bash
curl -sS "$BASE/dpps/$ENC/delegation" -H "$(auth)" | jq .
```

```json
{ "jti": "b2f1c9e4a7d05386", "exp": 1794736000,
  "act": ["create", "update", "delete"], "collection": "4",
  "base_url": "https://dpp.go-data.at" }
```

The values come back as stored, unverified — an expired mandate is what you are
asking about — and `null` throughout when the stored assertion can no longer be
read.

---

## Appendix — Generic status codes (EN 18222:2026, Table 15)

| Generic code | HTTP |
|---|---|
| `Success` | 200 |
| `SuccessCreated` | 201 |
| `SuccessNoContent` | 204 |
| `ClientErrorBadRequest` | 400 |
| `ClientNotAuthorized` | 401 |
| `ClientForbidden` | 403 |
| `ClientErrorResourceNotFound` | 404 |
| `ClientResourceConflict` | 409 |
| `ServerInternalError` | 500 |
| `ServerErrorBadGateway` | 502 |

Failed calls return a Result object (EN 18222:2026, Table 12), e.g.:

```json
{
  "statusCode": "ClientErrorResourceNotFound",
  "message": [
    {
      "messageType": "Error",
      "text": "Collection not found",
      "correlationId": "0d5a9c31-…",
      "timestamp": "2026-08-03T10:05:33Z"
    }
  ]
}
```
