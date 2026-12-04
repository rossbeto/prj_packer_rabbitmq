"""rmqdefs: produce RabbitMQ definitions documents safely.

No plaintext password is ever written: the template names an environment variable, the renderer
hashes its value locally, and the validator checks the result before it is uploaded anywhere.
"""

__all__ = ["DefinitionsError"]


class DefinitionsError(Exception):
    """A definitions document or template cannot be processed. The message never carries a secret."""
