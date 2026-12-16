/// Account roles. The cloud server's VENDOR role does not exist on a phone server.
enum Role {
  admin,
  manager,
  tenant;

  /// The API spelling: `ADMIN`, `MANAGER`, `TENANT`.
  String get api => name.toUpperCase();

  static Role parse(String s) => Role.values.firstWhere((r) => r.api == s);
}

/// The signed-in caller, read from the access token.
class AuthUser {
  const AuthUser({required this.userId, required this.orgId, required this.role, required this.name, this.tenantId});

  final String userId;
  final String orgId;
  final Role role;
  final String name;

  /// For tenants: their tenant record.
  final String? tenantId;

  bool get isAdmin => role == Role.admin;
  bool get isManager => role == Role.manager;
  bool get isStaff => role == Role.admin || role == Role.manager;
  bool get isTenant => role == Role.tenant;
}
