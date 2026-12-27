# /// script
# dependencies = ["jsonschema[format]>=4.23,<5", "openapi-spec-validator>=0.7,<0.9"]
# ///
"""Run with uv run scripts/validate.py from the package directory."""
import json
import os
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory

from jsonschema import Draft202012Validator as Validator
from openapi_spec_validator import validate

with TemporaryDirectory() as tmp:
    path = Path(tmp) / "examples.json"
    subprocess.run(["mix", "run", "scripts/examples.exs", path],
                   env={**os.environ, "MIX_ENV": "test"}, check=True)
    examples = json.loads(path.read_text())

documents = examples["documents"]
for doc in documents.values():
    validate(doc)
    for schema in doc["components"]["schemas"].values():
        Validator.check_schema(schema)
for schema in examples["inputs"]:
    Validator.check_schema(schema)

for name, path, method, status, media, body in examples["cases"]:
    doc = documents[name]
    response = doc["paths"][path][method]["responses"][status]
    schema = response["content"][media]["schema"]
    # Keep local component references rooted in the original OpenAPI document.
    validator = Validator(dict(schema, components=doc["components"]),
                          format_checker=Validator.FORMAT_CHECKER)
    validator.validate(body)
    if path == "/desk_cases/{id}" and method == "get":
        # A mask can produce null. An integer must still fail through the $ref.
        body["data"]["attributes"]["notes"] = 7
        if validator.is_valid(body):
            raise ValueError("masked string is no longer type checked")
    if path == "/desk_cases" and method == "post":
        request = doc["paths"][path][method]["requestBody"]
        schema = request["content"]["application/vnd.api+json"]["schema"]
        payload = {"data": {"attributes": {"subject": "New case" if status == "201" else "x"}}}
        inputs = Validator(schema)
        if not request["required"] or inputs.is_valid({}) or inputs.is_valid({"data": {}}):
            raise ValueError("create operation accepts missing attributes")
        if inputs.is_valid(payload) != (status == "201"):
            raise ValueError("request schema disagrees with the create operation")

print(f'Validated {len(documents)} OpenAPI documents, {len(examples["inputs"])} '
      f'input schemas and {len(examples["cases"])} HTTP responses.')
