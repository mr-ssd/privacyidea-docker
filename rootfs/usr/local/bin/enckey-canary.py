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


class ConfigLoadError(Exception):
    """The effective configuration file could not be loaded."""


def _effective_config_path():
    """Resolve the configuration file the gunicorn workers will load.

    The workers receive ``$PI_CFG_DIR/$PI_CFG_FILE`` as one path, so the two
    values are concatenated, not joined. Flask then resolves a relative path
    against the application root (the privacyidea package directory), not the
    working directory. ``PRIVACYIDEA_CONFIGFILE`` wins when it is present in
    the environment, exactly as it does inside the app factory. An empty
    variable is passed through, as the entrypoint's literal expansion does, so
    a deliberately empty ``PI_CFG_FILE`` does not silently select the default.
    """
    if "PRIVACYIDEA_CONFIGFILE" in os.environ:
        candidate = os.environ["PRIVACYIDEA_CONFIGFILE"]
    else:
        config_dir = os.environ.get("PI_CFG_DIR")
        if config_dir is None:
            config_dir = "/etc/privacyidea"
        config_file = os.environ.get("PI_CFG_FILE")
        if config_file is None:
            config_file = "pi.cfg"
        candidate = f"{config_dir}/{config_file}"
    return _resolve_like_flask(candidate)


def _resolve_like_flask(path):
    if os.path.isabs(path):
        return path
    import privacyidea.app

    return os.path.join(
        os.path.dirname(os.path.abspath(privacyidea.app.__file__)), path
    )


def _create_app(path):
    """Create the app exactly as the image's gunicorn workers do.

    The factory calls ``Config.from_pyfile`` itself and swallows an ``OSError``
    from it, continuing with fallback settings. Wrap that one call for the
    duration of app creation so the same, single evaluation of the file raises
    instead: the config is loaded once per command, and a missing, unreadable
    or failing file aborts before any database initialisation or lookup.
    """
    import flask
    from privacyidea.app import create_app

    original = flask.Config.from_pyfile

    def strict_from_pyfile(self, filename, silent=False):
        try:
            return original(self, filename, silent=silent)
        except (Exception, SystemExit) as error:
            raise ConfigLoadError("could not load the configuration") from error

    flask.Config.from_pyfile = strict_from_pyfile
    try:
        return create_app(config_name="production", config_file=path, silent=True)
    finally:
        flask.Config.from_pyfile = original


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
    except ConfigLoadError:
        return 2, MSG_CONFIG_UNREADABLE, True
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
    except ConfigLoadError:
        return 2, MSG_CONFIG_UNREADABLE, True
    except Exception:
        return 2, MSG_VERIFY_FAILED, True
    if decrypted == CANARY_PLAINTEXT:
        return 0, MSG_VERIFIED, False
    return 2, MSG_MISMATCH, True


def _run(argv):
    if len(argv) != 2 or argv[1] not in ("install", "verify"):
        return 2, USAGE, True

    path = _effective_config_path()
    if argv[1] == "install":
        return install(path)
    return verify(path)


def _silenced_run(argv):
    """Run the command with file descriptors 1 and 2 pointed at /dev/null.

    privacyIDEA prints and logs freely during app creation, and a configuration
    file or a helper it starts can write to the inherited stdout/stderr too.
    Redirecting the descriptors, not just the Python streams, keeps every one
    of those writes out of the container log; only the outcome line is emitted
    afterwards.
    """
    sys.stdout.flush()
    sys.stderr.flush()
    saved_stdout = os.dup(1)
    saved_stderr = os.dup(2)
    sink = os.open(os.devnull, os.O_WRONLY)
    try:
        os.dup2(sink, 1)
        os.dup2(sink, 2)
        try:
            return _run(argv)
        finally:
            # Flush anything the config or the libraries buffered before the
            # descriptors are restored, or it would reach the real streams
            # at interpreter exit.
            sys.stdout.flush()
            sys.stderr.flush()
            os.dup2(saved_stdout, 1)
            os.dup2(saved_stderr, 2)
    finally:
        os.close(sink)
        os.close(saved_stdout)
        os.close(saved_stderr)


def main(argv):
    logging.disable(logging.CRITICAL)
    status, message, is_error = _silenced_run(argv)
    stream = sys.stderr if is_error else sys.stdout
    stream.write(message + "\n")
    stream.flush()
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv))
