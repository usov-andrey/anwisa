"""Compose YAML into source-marked nodes without constructing Python objects."""

from .composer import Composer
from .error import YAMLError
from .nodes import MappingNode, ScalarNode, SequenceNode
from .parser import Parser
from .reader import Reader
from .scanner import Scanner


class Document(Reader, Scanner, Parser, Composer):
    def __init__(self, text):
        Reader.__init__(self, text)
        Scanner.__init__(self)
        Parser.__init__(self)
        Composer.__init__(self)

    def resolve(self, kind, value, implicit):
        # GitHub's scanner needs scalar spellings, including quoted 0 and the
        # key "on". No implicit conversion or object construction is needed.
        return None

    def descend_resolver(self, parent, index):
        pass

    def ascend_resolver(self):
        pass


def compose(text):
    return Document(text).get_single_node()
