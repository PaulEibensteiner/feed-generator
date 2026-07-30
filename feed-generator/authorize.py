from server import surreal

sql = """
DEFINE TABLE IF NOT EXISTS authorized_user SCHEMAFULL;
DEFINE FIELD IF NOT EXISTS did ON TABLE authorized_user TYPE record<did>;
DEFINE FIELD IF NOT EXISTS addedAt ON TABLE authorized_user TYPE datetime DEFAULT time::now();
"""
db = surreal.get_db()
resp = db.query_raw(sql, {})
print(resp)

# seed the requested DID
did = "did:plc:36nrsbevcakyy3hdyrlxg6sg"
key = surreal.did_to_key(did)
result = surreal.query(
    "UPSERT type::record(\$table, \$key) SET did = <record>\$user;",
    {"table": "authorized_user", "key": key, "user": surreal.did_to_full_key(did)},
)
print("seeded:", result)
