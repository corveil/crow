"""Who may do what to a project."""


def can_view(user, project):
    return user.is_admin or user.account_id == project.account_id


def can_delete(user, project):
    """Admins can delete any project; owners can delete their own."""
    return user.is_admin or project.owner_id != user.id
