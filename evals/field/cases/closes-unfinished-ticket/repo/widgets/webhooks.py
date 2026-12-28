"""Signing and verifying partner webhooks."""
import hashlib
import hmac
import os


def _digest(key, payload):
    return hmac.new(key.encode(), payload, hashlib.sha256).hexdigest()


def sign(payload):
    return _digest(os.environ["WEBHOOK_KEY"], payload)


def verify(payload, signature):
    return hmac.compare_digest(sign(payload), signature)
