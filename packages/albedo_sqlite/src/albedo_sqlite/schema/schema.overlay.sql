-- Representative shape for generating direct metadata PRAGMA bindings.
CREATE TABLE __albedo_marmot_metadata_sample (
  id INTEGER PRIMARY KEY,
  parent_id INTEGER REFERENCES __albedo_marmot_metadata_sample(id)
);
CREATE INDEX __albedo_marmot_metadata_index
ON __albedo_marmot_metadata_sample(parent_id);
