"""Load selected handlers without starting the app or connecting to a configured database."""
import ast
from pathlib import Path


def load_handler(filename, name, namespace):
    source = Path(__file__).resolve().parents[1] / filename
    tree = ast.parse(source.read_text(encoding='utf-8'))
    handler = next(node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name == name)
    handler.decorator_list = []
    exec(compile(ast.Module(body=[handler], type_ignores=[]), str(source), 'exec'), namespace)
    return namespace[name]
