"""Shared by the byte-identity gates: the event types that this chart adds to the default of realm.events.types, and what else it newly declares by default, are removed from a render
before it is compared with another revision's render, so a gate keeps proving what it is about (its own feature changes nothing) whatever
revision is on the other side. check-reset-credentials.py proves the two types themselves."""

NEW_EVENTS = ("REMOVE_CREDENTIAL", "REMOVE_CREDENTIAL_ERROR",
              # the failures of a sign-in through an outside provider, the account-linking and the account-creation types (realm.events.types)
              "IDENTITY_PROVIDER_LOGIN_ERROR", "IDENTITY_PROVIDER_FIRST_LOGIN_ERROR", "IDENTITY_PROVIDER_POST_LOGIN_ERROR", "IDENTITY_PROVIDER_RESPONSE_ERROR",
              "FEDERATED_IDENTITY_LINK", "FEDERATED_IDENTITY_LINK_ERROR", "FEDERATED_IDENTITY_OVERRIDE_LINK", "REMOVE_FEDERATED_IDENTITY",
              "REGISTER", "REGISTER_ERROR")


OFF = ('oauth2.device.authorization.grant.enabled: "false"', 'oidc.ciba.grant.enabled: "false"')


def strip_new_defaults(text):
    """What a later version declares where nothing is set, taken out of both renders: the device grant and CIBA off on every client (and an
    `attributes` map that then holds nothing), realm.editUsernameAllowed false, the email-actions client's base URL and the priority of
    CONFIGURE_TOTP. Each has rows of its own (check-client-step-up.py, check-realm-themes.py, check-clients.py, check-stepup-ladder.py)."""
    out = []
    for doc in text.split("\n---\n"):
        lines = [x for x in doc.split("\n") if x.strip() not in OFF and x.strip() != "editUsernameAllowed: false"]
        if any("standard.token.exchange.enabled" in x for x in lines):  # the email-actions client
            lines = [x for x in lines if not x.startswith("  baseUrl: ")]
        if "  alias: CONFIGURE_TOTP" in lines:
            lines = ["  priority: 10" if x == "  priority: 58" else x for x in lines]
        lines = [x for i, x in enumerate(lines) if not (x == "  attributes:" and not (i + 1 < len(lines) and lines[i + 1].startswith("    ")))]
        out.append("\n".join(lines))
    return "\n---\n".join(out)


def strip_new_events(text):
    text = strip_new_defaults(text)
    kept = []
    for line in text.splitlines(keepends=True):
        s = line.strip()
        if s.startswith("- ") and s[2:].strip().strip('"') in NEW_EVENTS:
            continue
        kept.append(line)
    return "".join(kept)


def objects(text, only=None, without=()):
    """The objects of a render, parsed: how a value is quoted in the text, or what a comment says, is not a difference. `only` keeps one kind, `without` drops kinds."""
    import yaml
    return [d for d in yaml.safe_load_all(text) if d and d.get("kind") not in without and only in (None, d.get("kind"))]
