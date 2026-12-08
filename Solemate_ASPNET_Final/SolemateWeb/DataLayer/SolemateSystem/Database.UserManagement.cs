using System;
using System.Linq;

namespace SolemateSystem
{
    public static partial class Database
    {
        // ==========================================
        // VALIDATE ACCOUNT INFORMATION
        // ==========================================

        private static void ValidateAccountDetails(
            string fullName,
            string username,
            string role)
        {
            if (string.IsNullOrWhiteSpace(fullName))
                throw new Exception(
                    "Full name is required.");

            if (fullName.Length > 120)
                throw new Exception(
                    "Full name cannot exceed 120 characters.");

            if (string.IsNullOrWhiteSpace(username))
                throw new Exception(
                    "Username is required.");

            if (username.Length > 50)
                throw new Exception(
                    "Username cannot exceed 50 characters.");

            if (role != "Admin" && role != "Staff")
                throw new Exception(
                    "Only Admin and Staff roles are allowed.");
        }

        // ==========================================
        // PROTECT LAST ACTIVE ADMIN
        // ==========================================

        private static void ProtectLastAdmin(
            SolemateDataContext db,
            Employee employee)
        {
            if (employee.RoleName != "Admin" ||
                !employee.IsActive)
            {
                return;
            }

            int activeAdmins = db.Employees.Count(
                x => x.RoleName == "Admin" &&
                     x.IsActive &&
                     x.SolemateAccounts.Any());

            if (activeAdmins <= 1)
            {
                throw new Exception(
                    "The last active administrator " +
                    "cannot be removed or demoted.");
            }
        }

        // ==========================================
        // UPDATE USER ACCOUNT
        // ==========================================

        public static void UpdateAccount(
            SessionUser user,
            int employeeId,
            string fullName,
            string username,
            string role)
        {
            fullName = (fullName ?? "").Trim();

            username = (username ?? "")
                .Trim()
                .ToLowerInvariant();

            ValidateAccountDetails(
                fullName, username, role);

            Transaction(db =>
            {
                RequireRole(db, user, "Admin");

                var employee = db.Employees
                    .FirstOrDefault(x =>
                        x.EmployeeId == employeeId);

                var account = db.SolemateAccounts
                    .FirstOrDefault(x =>
                        x.EmployeeId == employeeId);

                if (employee == null || account == null)
                {
                    throw new Exception(
                        "User account was not found.");
                }

                if (employee.RoleName != "Admin" &&
                    employee.RoleName != "Staff")
                {
                    throw new Exception(
                        "Unsupported account role.");
                }

                bool usernameExists =
                    db.SolemateAccounts.Any(x =>
                        x.Username == username &&
                        x.EmployeeId != employeeId);

                if (usernameExists)
                {
                    throw new Exception(
                        "Username already exists.");
                }

                // Prevent self-demotion.

                if (employeeId == user.EmployeeId &&
                    role != "Admin")
                {
                    throw new Exception(
                        "You cannot change your own " +
                        "administrator role.");
                }

                // Protect the last active administrator.

                if (employee.RoleName == "Admin" &&
                    role != "Admin")
                {
                    ProtectLastAdmin(db, employee);
                }

                string previousUsername =
                    account.Username;

                employee.FullName = fullName;
                employee.RoleName = role;

                account.Username = username;

                Log(db,
                    "Account updated: " +
                    previousUsername +
                    " by " + user.Username + ".");
            });
        }

        // ==========================================
        // ACTIVATE OR DEACTIVATE ACCOUNT
        // ==========================================

        public static void SetAccountStatus(
            SessionUser user,
            int employeeId,
            bool isActive)
        {
            Transaction(db =>
            {
                RequireRole(db, user, "Admin");

                var employee = db.Employees
                    .FirstOrDefault(x =>
                        x.EmployeeId == employeeId);

                var account = db.SolemateAccounts
                    .FirstOrDefault(x =>
                        x.EmployeeId == employeeId);

                if (employee == null || account == null)
                {
                    throw new Exception(
                        "User account was not found.");
                }

                if (employee.RoleName != "Admin" &&
                    employee.RoleName != "Staff")
                {
                    throw new Exception(
                        "Unsupported account role.");
                }

                if (employeeId == user.EmployeeId &&
                    !isActive)
                {
                    throw new Exception(
                        "You cannot deactivate your own account.");
                }

                if (!isActive)
                {
                    ProtectLastAdmin(db, employee);
                }

                employee.IsActive = isActive;

                Log(db,
                    "Account " +
                    (isActive
                        ? "activated: "
                        : "deactivated: ") +
                    account.Username +
                    " by " + user.Username + ".");
            });
        }

        // ==========================================
        // DELETE ACCOUNT (SOFT DELETE)
        // ==========================================

        public static void DeleteAccount(
            SessionUser user,
            int employeeId)
        {
            Transaction(db =>
            {
                RequireRole(db, user, "Admin");

                var employee = db.Employees
                    .FirstOrDefault(x =>
                        x.EmployeeId == employeeId);

                var account = db.SolemateAccounts
                    .FirstOrDefault(x =>
                        x.EmployeeId == employeeId);

                if (employee == null || account == null)
                {
                    throw new Exception(
                        "User account was not found.");
                }

                if (employee.RoleName != "Admin" &&
                    employee.RoleName != "Staff")
                {
                    throw new Exception(
                        "Unsupported account role.");
                }

                if (employeeId == user.EmployeeId)
                {
                    throw new Exception(
                        "You cannot delete your own account.");
                }

                ProtectLastAdmin(db, employee);

                // Preserve historical employee records.
                // Inactive accounts cannot log in.

                employee.IsActive = false;

                Log(db,
                    "Account soft-deleted: " +
                    account.Username +
                    " by " + user.Username + ".");
            });
        }

        // ==========================================
        // RESET USER PASSWORD
        // ==========================================

        public static void ResetAccountPassword(
            SessionUser user,
            int employeeId,
            string newPassword)
        {
            if (string.IsNullOrWhiteSpace(newPassword) ||
                newPassword.Length < 8)
            {
                throw new Exception(
                    "Password must contain at least " +
                    "8 characters.");
            }

            if (newPassword.Length > 128)
            {
                throw new Exception(
                    "Password cannot exceed 128 characters.");
            }

            Transaction(db =>
            {
                RequireRole(db, user, "Admin");

                var account = db.SolemateAccounts
                    .FirstOrDefault(x =>
                        x.EmployeeId == employeeId);

                var employee = db.Employees
                    .FirstOrDefault(x =>
                        x.EmployeeId == employeeId);

                if (account == null || employee == null)
                {
                    throw new Exception(
                        "User account was not found.");
                }

                if (employee.RoleName != "Admin" &&
                    employee.RoleName != "Staff")
                {
                    throw new Exception(
                        "Unsupported account role.");
                }

                string salt = GenerateSalt();

                account.PasswordSalt = salt;

                account.PasswordHash =
                    HashPassword(newPassword, salt);

                Log(db,
                    "Password reset for account: " +
                    account.Username +
                    " by " + user.Username + ".");
            });
        }
    }
}
