"""Settings, all from environment variables so compose controls them."""
import os


def _int(name, default):
    return int(os.environ.get(name, default))


DB_HOST = os.environ.get("DB_HOST", "hd-nlb")        # the Heimdall endpoint (the NLB stand-in)
DB_PORT = _int("DB_PORT", 5432)
DB_USER = os.environ.get("DB_USER", "hdadmin")
DB_PASSWORD = os.environ.get("DB_PASSWORD", "ChangeMe-Lab-2026")
DB_NAME = os.environ.get("DB_NAME", "appdb")

POOL_MIN = _int("POOL_MIN", 4)
POOL_MAX = _int("POOL_MAX", 12)
# psycopg switches a statement to a server-side prepared statement after this many uses
# (0 = prepare immediately, -1 = never). Verified to work through Heimdall.
DB_PREPARE = _int("DB_PREPARE", 5)

CONNINFO = (f"host={DB_HOST} port={DB_PORT} user={DB_USER} password={DB_PASSWORD} "
            f"dbname={DB_NAME} connect_timeout=15 application_name=shop")
