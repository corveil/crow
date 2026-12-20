from types import SimpleNamespace as NS

from widgets.permissions import can_delete


def test_admin_can_delete():
    assert can_delete(NS(is_admin=True, id=1), NS(owner_id=2))


def test_admin_can_delete_own_project():
    assert can_delete(NS(is_admin=True, id=1), NS(owner_id=1))
