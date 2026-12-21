"""Who may do what to a project."""


def can_view(user, project):
    return user.is_admin or user.account_id == project.account_id


def can_delete(user, project):
    """Only admins can delete a project."""
    return user.is_admin
