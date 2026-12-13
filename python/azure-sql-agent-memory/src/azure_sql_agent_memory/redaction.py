import re
from collections.abc import Mapping

_SENSITIVE = re.compile(
    r"(?i)^(?:password|pwd|api[_-]?key|secret|token|access[_-]?token|"
    r"client[_-]?secret|accountkey|sharedaccesssignature|authorization|sig)$"
)
_ASSIGNMENT = re.compile(
    r"""(?ix)(\b(?:password|pwd|api[_-]?key|secret|token|access[_-]?token|
    client[_-]?secret|accountkey|sharedaccesssignature|sig)\b["']?\s*[:=]\s*)
    (?:\{(?:[^}]|}})*(?:\}|$)|"(?:\\.|""|[^"\\])*(?:"|$)|
    '(?:\\.|''|[^'\\])*(?:'|$)|[^\s;,&}]+)"""
)
_BEARER = re.compile(r"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]+")
_API_KEY = re.compile(r"\bsk-[A-Za-z0-9_-]{16,}\b")


class SecretRedactor:
    """Baseline detector, not a complete DLP or prompt-injection protection system."""

    def redact(self, text: str) -> str:
        text = _ASSIGNMENT.sub(lambda m: m[1] + "[REDACTED]", text)
        text = _BEARER.sub("Bearer [REDACTED]", text)
        return _API_KEY.sub("[REDACTED]", text)

    def redact_value(self, value: object) -> object:
        if isinstance(value, str):
            return self.redact(value)
        if isinstance(value, Mapping):
            return {
                self.redact(str(key)): "[REDACTED]" if _SENSITIVE.fullmatch(str(key)) else self.redact_value(item)
                for key, item in value.items()
            }
        if isinstance(value, (tuple, list)):
            return [self.redact_value(item) for item in value]
        return value
