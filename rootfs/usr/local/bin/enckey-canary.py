#!/opt/privacyidea/bin/python
"""Fail-closed encryption-key canary for the privacyIDEA container.

``install`` records a canary -- a fixed known plaintext encrypted with the
configured encryption key -- in the privacyIDEA configuration table under the
reserved key ``__enckey_canary_v1`` and leaves an existing row unchanged.
``verify`` decrypts that row and reports whether the key on disk still matches
the one the database was built with.

Exit status:
  0  the key matches (verify) or the canary is recorded (install)
  1  no canary exists (verify only: a warning, the container continues)
  2  the canary does not decrypt, or the check could not complete
"""

import logging
import os
import sys

RESERVED_KEY = "__enckey_canary_v1"
CANARY_PLAINTEXT = "PRIVACYIDEA_ENCKEY_CANARY_V1"
CANARY_DESCRIPTION = "enckey canary"

USAGE = "Usage: enckey-canary.py {install|verify}"

MSG_CONFIG_UNREADABLE = (
    "[enckey-canary] ERROR: Could not read the effective configuration file. "
    "Check the configuration. Refusing to start."
)
MSG_INSTALLED = "[enckey-canary] Installed __enckey_canary_v1."
MSG_EXISTS = "[enckey-canary] __enckey_canary_v1 already exists."
MSG_INSTALL_FAILED = (
    "[enckey-canary] ERROR: Could not install __enckey_canary_v1. "
    "Check the configuration, database and encryption module. Refusing to start."
)
MSG_VERIFIED = (
    "[enckey-canary] __enckey_canary_v1 verified. "
    "The encryption key matches the database."
)
MSG_MISSING = (
    "[enckey-canary] WARNING: __enckey_canary_v1 is missing. "
    "The encryption key is unverified."
)
MSG_MISMATCH = (
    "[enckey-canary] ERROR: __enckey_canary_v1 verification failed. "
    "The encryption key does not match the database canary or the canary "
    "could not be decrypted. Refusing to start."
)
MSG_VERIFY_FAILED = (
    "[enckey-canary] ERROR: Could not verify __enckey_canary_v1. "
    "Check the configuration, database and encryption module. Refusing to start."
)


def _emit(message, error=False):
    """Write one fixed diagnostic line; success to stdout, the rest to stderr."""
    stream = sys.stderr if error else sys.stdout
    stream.write(message + "\n")
    stream.flush()


def _effective_config_path():
    """Resolve the configuration file the gunicorn workers will load.

    ``PRIVACYIDEA_CONFIGFILE`` wins when it is present in the environment, as
    it does inside privacyIDEA's app factory; otherwise the image's
    ``PI_CFG_DIR``/``PI_CFG_FILE`` defaults apply.
    """
    if "PRIVACYIDEA_CONFIGFILE" in os.environ:
        return os.environ["PRIVACYIDEA_CONFIGFILE"]
    return os.path.join(
        os.environ.get("PI_CFG_DIR") or "/etc/privacyidea",
        os.environ.get("PI_CFG_FILE") or "pi.cfg",
    )


def _config_is_readable(path):
    """A missing, unreadable or non-regular config file must refuse startup.

    The app factory swallows the ``OSError`` from an unreadable config and
    continues with defaults, so this check runs before app creation and never
    falls back to another configuration.
    """
    if not path or not os.path.isfile(path):
        return False
    try:
        with open(path, "rb") as handle:
            handle.read(1)
    except OSError:
        return False
    return True


def _create_app(path):
    """Create the app exactly as the image's gunicorn workers do."""
    from privacyidea.app import create_app

    return create_app(config_name="production", config_file=path, silent=True)


def _canary_row():
    from sqlalchemy import select

    from privacyidea.models import Config, db

    return db.session.execute(
        select(Config).filter_by(Key=RESERVED_KEY)
    ).scalar_one_or_none()


def _rollback():
    try:
        from privacyidea.models import db

        db.session.rollback()
    except Exception:
        pass


def install(path):
    """Record the canary once; leave an existing row exactly as it is."""
    try:
        from privacyidea.lib.crypto import encryptPassword
        from privacyidea.models import Config, db

        app = _create_app(path)
        with app.app_context():
            if _canary_row() is not None:
                _emit(MSG_EXISTS)
                return 0
            row = Config(
                RESERVED_KEY,
                encryptPassword(CANARY_PLAINTEXT),
                Description=CANARY_DESCRIPTION,
            )
            db.session.add(row)
            db.session.commit()
    except Exception:
        _rollback()
        _emit(MSG_INSTALL_FAILED, error=True)
        return 2
    _emit(MSG_INSTALLED)
    return 0


def verify(path):
    """Decrypt the canary and report whether the configured key matches."""
    try:
        from privacyidea.lib.crypto import decryptPassword

        app = _create_app(path)
        with app.app_context():
            row = _canary_row()
            if row is None:
                _emit(MSG_MISSING, error=True)
                return 1
            decrypted = decryptPassword(row.Value)
    except Exception:
        _emit(MSG_VERIFY_FAILED, error=True)
        return 2
    if decrypted == CANARY_PLAINTEXT:
        _emit(MSG_VERIFIED)
        return 0
    _emit(MSG_MISMATCH, error=True)
    return 2


def main(argv):
    # Emit only the fixed diagnostics below: privacyIDEA's libraries log freely
    # during app creation and crypto, and none of their output is a contract.
    logging.disable(logging.CRITICAL)

    if len(argv) != 2 or argv[1] not in ("install", "verify"):
        _emit(USAGE, error=True)
        return 2

    path = _effective_config_path()
    if not _config_is_readable(path):
        _emit(MSG_CONFIG_UNREADABLE, error=True)
        return 2

    if argv[1] == "install":
        return install(path)
    return verify(path)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
