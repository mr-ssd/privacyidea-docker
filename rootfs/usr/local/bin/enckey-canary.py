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

import contextlib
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


def _effective_config_path():
    """Resolve the configuration file the gunicorn workers will load.

    The workers receive ``$PI_CFG_DIR/$PI_CFG_FILE`` as one path, so the two
    values are concatenated, not joined. Flask then resolves a relative path
    against the application root (the privacyidea package directory), not the
    working directory. ``PRIVACYIDEA_CONFIGFILE`` wins when it is present in
    the environment, exactly as it does inside the app factory.
    """
    if "PRIVACYIDEA_CONFIGFILE" in os.environ:
        candidate = os.environ["PRIVACYIDEA_CONFIGFILE"]
    else:
        config_dir = os.environ.get("PI_CFG_DIR") or "/etc/privacyidea"
        config_file = os.environ.get("PI_CFG_FILE") or "pi.cfg"
        candidate = f"{config_dir}/{config_file}"
    return _resolve_like_flask(candidate)


def _resolve_like_flask(path):
    if os.path.isabs(path):
        return path
    import privacyidea.app

    return os.path.join(
        os.path.dirname(os.path.abspath(privacyidea.app.__file__)), path
    )


def _config_is_readable(path):
    """A missing, unreadable or non-regular config file must refuse startup."""
    if not path or not os.path.isfile(path):
        return False
    try:
        with open(path, "rb") as handle:
            handle.read(1)
    except OSError:
        return False
    return True


def _config_loads(path):
    """Execute the configuration file exactly as the app factory will.

    Readability alone proves nothing: Flask compiles and executes the file, and
    privacyIDEA swallows an ``OSError`` raised during that execution
    (``from_pyfile`` in ``app.py``) and continues with fallback settings. A
    readable file whose evaluation fails must therefore refuse startup here,
    before any database work, instead of letting the factory fall back.
    """
    try:
        from flask import Config

        probe = Config(root_path="/")
        probe.from_pyfile(path, silent=False)
    except (Exception, SystemExit):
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


def install(path):
    """Record the canary once; leave an existing row exactly as it is."""
    try:
        from privacyidea.lib.crypto import encryptPassword
        from privacyidea.models import Config, db

        app = _create_app(path)
        with app.app_context():
            if _canary_row() is not None:
                return 0, MSG_EXISTS, False
            row = Config(
                RESERVED_KEY,
                encryptPassword(CANARY_PLAINTEXT),
                Description=CANARY_DESCRIPTION,
            )
            db.session.add(row)
            try:
                db.session.commit()
            except Exception:
                db.session.rollback()
                return 2, MSG_INSTALL_FAILED, True
    except Exception:
        return 2, MSG_INSTALL_FAILED, True
    return 0, MSG_INSTALLED, False


def verify(path):
    """Decrypt the canary and report whether the configured key matches."""
    try:
        from privacyidea.lib.crypto import decryptPassword

        app = _create_app(path)
        with app.app_context():
            row = _canary_row()
            if row is None:
                return 1, MSG_MISSING, True
            decrypted = decryptPassword(row.Value)
    except Exception:
        return 2, MSG_VERIFY_FAILED, True
    if decrypted == CANARY_PLAINTEXT:
        return 0, MSG_VERIFIED, False
    return 2, MSG_MISMATCH, True


def _run(argv):
    if len(argv) != 2 or argv[1] not in ("install", "verify"):
        return 2, USAGE, True

    path = _effective_config_path()
    if not _config_is_readable(path) or not _config_loads(path):
        return 2, MSG_CONFIG_UNREADABLE, True

    if argv[1] == "install":
        return install(path)
    return verify(path)


def main(argv):
    # Emit only the fixed diagnostics below: privacyIDEA's libraries print and
    # log freely during app creation and crypto, and none of that output is a
    # contract. Everything the command does runs with stdout and stderr
    # redirected to a sink; only the outcome line reaches the container logs.
    logging.disable(logging.CRITICAL)
    real_stdout, real_stderr = sys.stdout, sys.stderr
    sink = open(os.devnull, "w")
    try:
        with contextlib.redirect_stdout(sink), contextlib.redirect_stderr(sink):
            status, message, is_error = _run(argv)
    finally:
        sink.close()
    stream = real_stderr if is_error else real_stdout
    stream.write(message + "\n")
    stream.flush()
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv))
