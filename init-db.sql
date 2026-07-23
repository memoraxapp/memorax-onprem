-- Postgres embutido do bundle on-prem: habilita pgvector antes das migrations (#123).
-- Rodado uma vez pelo entrypoint do Postgres na primeira inicialização do volume.
CREATE EXTENSION IF NOT EXISTS vector;
