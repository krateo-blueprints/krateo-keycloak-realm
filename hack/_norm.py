"""Shared by the byte-identity gates: the event types that this chart adds to the default of realm.events.types are removed from a render
before it is compared with another revision's render, so a gate keeps proving what it is about (its own feature changes nothing) whatever
revision is on the other side. check-reset-credentials.py proves the two types themselves."""

NEW_EVENTS = ("REMOVE_CREDENTIAL", "REMOVE_CREDENTIAL_ERROR",
              # the failures of a sign-in through an outside provider, the account-linking and the account-creation types (realm.events.types)
              "IDENTITY_PROVIDER_LOGIN_ERROR", "IDENTITY_PROVIDER_FIRST_LOGIN_ERROR", "IDENTITY_PROVIDER_POST_LOGIN_ERROR", "IDENTITY_PROVIDER_RESPONSE_ERROR",
              "FEDERATED_IDENTITY_LINK", "FEDERATED_IDENTITY_LINK_ERROR", "FEDERATED_IDENTITY_OVERRIDE_LINK", "REMOVE_FEDERATED_IDENTITY",
              "REGISTER", "REGISTER_ERROR")


def strip_new_events(text):
    kept = []
    for line in text.splitlines(keepends=True):
        s = line.strip()
        if s.startswith("- ") and s[2:].strip().strip('"') in NEW_EVENTS:
            continue
        kept.append(line)
    return "".join(kept)
