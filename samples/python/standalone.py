"""Live Azure OpenAI + SQL example. No model or database calls happen on import."""
import argparse
import json
import os
import urllib.request
from urllib.parse import urlparse

from azure_sql_agent_memory import Memory, Scope, SqlMemoryClient, Turn


class AzureOpenAIEmbeddings:
    def __init__(self, endpoint: str, api_key: str, deployment: str) -> None:
        if urlparse(endpoint).scheme != "https":
            raise ValueError("Embedding endpoint must use HTTPS")
        self._url = endpoint.rstrip("/") + "/openai/v1/embeddings"
        self._key = api_key
        self._deployment = deployment

    def embed(self, text: str) -> list[float]:
        request = urllib.request.Request(
            self._url,
            data=json.dumps({"model": self._deployment, "input": text, "dimensions": 1536}).encode("utf-8"),
            headers={"api-key": self._key, "Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(request, timeout=60) as response:
            return json.load(response)["data"][0]["embedding"]


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--setup", action="store_true", help="Requires deployment credentials")
    args = parser.parse_args()
    embeddings = AzureOpenAIEmbeddings(
        os.environ["AZURE_OPENAI_ENDPOINT"], os.environ["AZURE_OPENAI_API_KEY"],
        os.environ["AZURE_OPENAI_EMBEDDING_DEPLOYMENT"],
    )
    client = SqlMemoryClient.connect(
        os.environ["SQL_MEMORY_CONNECTION_STRING"], embeddings,
        embedding_model=os.environ["SQL_MEMORY_EMBEDDING_MODEL_ID"],
    )
    scope = Scope(os.environ["SQL_MEMORY_TENANT_ID"], os.environ["SQL_MEMORY_USER_ID"])
    if args.setup:
        client.create_memory_store(scope)
    client.validate_topology(scope)
    turn = Turn("user", "I prefer vegetarian food.")
    client.append_turns(scope, "sample-thread", [turn])
    client.upsert_memory(scope, Memory(
        "The user prefers vegetarian food.", source_turn_ids=(turn.turn_id,), tags=("diet",),
    ))
    for row in client.search(scope, "What should I cook?"):
        print(row["memory_id"], row["score"], row["content"])


if __name__ == "__main__":
    main()
