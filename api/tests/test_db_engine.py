from app.database import engine


def test_engine_pings_pooled_connections_before_use():
    # A Postgres restart closes every pooled connection; without pre-ping the
    # API serves 500s ("connection is closed") until the pool cycles.
    assert engine.pool._pre_ping is True
