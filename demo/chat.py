"""Console client for chatting with the demo agents.

For each response, displays:
  - which MCP call the agent used to query Foundry IQ
  - the returned citations (url_citation)

Usage:
    pip install -r requirements.txt
    az login
    python chat.py                # uses AGENT_NAME from .env
    python chat.py agent-foundry-iq-acl
"""
import os
import sys
from pathlib import Path

from azure.ai.projects import AIProjectClient
from azure.identity import AzureCliCredential

def load_env(path: Path) -> None:
    if not path.exists():
        return
    for line in path.read_text(encoding="utf-8").splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            key, value = line.split("=", 1)
            os.environ.setdefault(key.strip(), value.strip())


def open_agent_client(project: AIProjectClient, agent_name: str):
    """Return (OpenAI client, extra_body), compatible with different SDK 2.x versions."""
    try:
        return project.get_openai_client(agent_name=agent_name), None
    except TypeError:
        client = project.get_openai_client()
        return client, {"agent_reference": {"name": agent_name, "type": "agent_reference"}}


def print_details(response) -> None:
    tools_used, citations = [], []
    for item in response.output or []:
        item_type = getattr(item, "type", "")
        if item_type == "message":
            for part in getattr(item, "content", None) or []:
                for ann in getattr(part, "annotations", None) or []:
                    if getattr(ann, "type", "") == "url_citation":
                        citations.append((getattr(ann, "title", "") or "", getattr(ann, "url", "")))
        elif item_type.endswith("_call"):
            label = getattr(item, "name", None) or item_type
            if label not in tools_used:
                tools_used.append(label)
    if tools_used:
        print(f"\n  \033[36mTools used:\033[0m {', '.join(tools_used)}")
    seen = set()
    for title, url in citations:
        if url not in seen:
            seen.add(url)
            print(f"  \033[33m[source]\033[0m {title} {url}")


def main() -> None:
    load_env(Path(__file__).with_name(".env"))
    endpoint = os.environ["FOUNDRY_PROJECT_ENDPOINT"]
    agent_name = sys.argv[1] if len(sys.argv) > 1 else os.environ.get("AGENT_NAME", "agent-foundry-iq")

    print(f"Project: {endpoint}\nAgent  : {agent_name}\nType 'exit' to quit.\n")
    credential = AzureCliCredential(subscription=os.environ.get("AZURE_SUBSCRIPTION_ID"))
    with AIProjectClient(endpoint=endpoint, credential=credential) as project:
        client, extra_body = open_agent_client(project, agent_name)
        previous_id = None
        while True:
            try:
                question = input("\033[32mYou:\033[0m ").strip()
            except (EOFError, KeyboardInterrupt):
                break
            if not question:
                continue
            if question.lower() in {"exit", "quit"}:
                break
            kwargs = {"input": question}
            if previous_id:
                kwargs["previous_response_id"] = previous_id
            if extra_body:
                kwargs["extra_body"] = extra_body
            response = client.responses.create(**kwargs)
            previous_id = response.id
            print(f"\n\033[35mAgent:\033[0m {response.output_text}")
            print_details(response)
            print()


if __name__ == "__main__":
    main()
