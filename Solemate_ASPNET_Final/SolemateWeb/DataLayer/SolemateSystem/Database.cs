using System;
using System.Linq;
using System.Data;
using System.Collections.Generic;
using System.Security.Cryptography;

namespace SolemateSystem
{
    // =====================================================
    // LOGGED-IN USER
    // =====================================================

    public class SessionUser
    {
        public int EmployeeId { get; set; }
        public string FullName { get; set; }
        public string Username { get; set; }
        public string Role { get; set; }

        public bool IsAdmin
        {
            get { return Role == "Admin"; }
        }
    }

    // =====================================================
    // DATABASE BACKEND - LINQ TO SQL
    // =====================================================

    public static partial class Database
    {
        private const int HashIterations = 600000;

        // =================================================
        // TEST DATABASE CONNECTION
        // =================================================

        public static bool TestConnection()
        {
            using (SolemateDataContext db =
                new SolemateDataContext(global::SolemateShared.SharedDatabase.ConnectionString))
            {
                db.Connection.Open();
                if (db.ExecuteQuery<int>("SELECT CASE WHEN OBJECT_ID(N'dbo.usp_ReconcileItemRestocks', N'P') IS NOT NULL AND OBJECT_ID(N'dbo.usp_RfReceive', N'P') IS NOT NULL AND OBJECT_ID(N'dbo.usp_RfCreateLowStock', N'P') IS NOT NULL AND OBJECT_ID(N'dbo.usp_RfReconcileIssues', N'P') IS NOT NULL THEN 1 ELSE 0 END").Single() != 1)
                    throw new InvalidOperationException("Run 08_SharedWorkflow.sql and 10_RF_Workflow.sql against SolemateDB before starting Solemate.");
                return true;
            }
        }

        // =================================================
        // PASSWORD SECURITY
        // =================================================

        private static string GenerateSalt()
        {
            byte[] salt = new byte[32];

            using (RandomNumberGenerator rng =
                RandomNumberGenerator.Create())
            {
                rng.GetBytes(salt);
            }

            return Convert.ToBase64String(salt);
        }

        private static string HashPassword(
            string password, string salt)
        {
            byte[] saltBytes =
                Convert.FromBase64String(salt);

            using (Rfc2898DeriveBytes pbkdf2 =
                new Rfc2898DeriveBytes(
                    password,
                    saltBytes,
                    HashIterations,
                    HashAlgorithmName.SHA256))
            {
                return Convert.ToBase64String(
                    pbkdf2.GetBytes(32));
            }
        }

        private static bool VerifyPassword(
            string password,
            string salt,
            string storedHash)
        {
            byte[] actual = Convert.FromBase64String(
                HashPassword(password, salt));

            byte[] expected =
                Convert.FromBase64String(storedHash);

            if (actual.Length != expected.Length)
                return false;

            int difference = 0;

            for (int i = 0; i < actual.Length; i++)
            {
                difference |= actual[i] ^ expected[i];
            }

            return difference == 0;
        }

        // =================================================
        // DATABASE TRANSACTIONS
        // =================================================

        private static void Transaction(
            Action<SolemateDataContext> action)
        {
            using (SolemateDataContext db =
                new SolemateDataContext(global::SolemateShared.SharedDatabase.ConnectionString))
            {
                db.Connection.Open();

                using (var transaction =
                    db.Connection.BeginTransaction(
                        IsolationLevel.Serializable))
                {
                    db.Transaction = transaction;

                    try
                    {
                        action(db);

                        db.SubmitChanges();

                        transaction.Commit();
                    }
                    catch
                    {
                        transaction.Rollback();
                        throw;
                    }
                }
            }
        }

        // =================================================
        // ROLE VALIDATION
        // =================================================

        private static void RequireRole(
            SolemateDataContext db,
            SessionUser user,
            params string[] allowedRoles)
        {
            if (user == null)
            {
                throw new Exception(
                    "Please log in first.");
            }

            var employee = db.Employees
                .FirstOrDefault(x =>
                    x.EmployeeId == user.EmployeeId &&
                    x.IsActive);

            if (employee == null ||
                employee.RoleName != user.Role ||
                !allowedRoles.Contains(employee.RoleName))
            {
                throw new Exception("Access denied.");
            }
        }

        // =================================================
        // INITIALIZE DEFAULT DEMO ACCOUNTS
        // =================================================

        public static void InitializeAccounts()
        {
            Transaction(db =>
            {
                // Seed only on a fresh installation.

                if (db.SolemateAccounts.Any())
                    return;

                InsertAccount(
                    db,
                    "System Administrator",
                    "admin",
                    "Admin123!",
                    "Admin");

                InsertAccount(
                    db,
                    "System Staff",
                    "staff",
                    "Staff123!",
                    "Staff");
            });
        }

        // =================================================
        // CREATE ACCOUNT - INTERNAL METHOD
        // =================================================

        private static void InsertAccount(
            SolemateDataContext db,
            string fullName,
            string username,
            string password,
            string role)
        {
            fullName = (fullName ?? "").Trim();

            username = (username ?? "").Trim()
                .ToLowerInvariant();

            if (string.IsNullOrWhiteSpace(fullName) ||
                fullName.Length > 120)
            {
                throw new Exception(
                    "Enter a valid full name.");
            }

            if (string.IsNullOrWhiteSpace(username) ||
                username.Length > 50)
            {
                throw new Exception(
                    "Enter a valid username.");
            }

            if (string.IsNullOrWhiteSpace(password) ||
                password.Length < 8)
            {
                throw new Exception(
                    "Password must have at least 8 characters.");
            }

            if (role != "Admin" &&
                role != "Staff")
            {
                throw new Exception("Invalid role.");
            }

            if (db.SolemateAccounts.Any(
                x => x.Username == username))
            {
                throw new Exception(
                    "Username already exists.");
            }

            Employee employee = new Employee
            {
                FullName = fullName,
                RoleName = role,
                IsActive = true
            };

            db.Employees.InsertOnSubmit(employee);

            db.SubmitChanges();

            string salt = GenerateSalt();

            SolemateAccount account =
                new SolemateAccount
                {
                    EmployeeId = employee.EmployeeId,
                    Username = username,
                    PasswordSalt = salt,
                    PasswordHash =
                        HashPassword(password, salt)
                };

            db.SolemateAccounts.InsertOnSubmit(account);

            db.SubmitChanges();

            Log(
                db,
                "UserManagement",
                "Account created: " + username);
        }

        // =================================================
        // ADMIN CREATE USER
        // =================================================

        public static void CreateAccount(
            SessionUser user,
            string fullName,
            string username,
            string password,
            string role)
        {
            Transaction(db =>
            {
                RequireRole(db, user, "Admin");

                InsertAccount(
                    db,
                    fullName,
                    username,
                    password,
                    role);
            });
        }

        // =================================================
        // LOGIN AUTHENTICATION
        // =================================================

        public static SessionUser Login(
            string username,
            string password)
        {
            username = (username ?? "").Trim()
                .ToLowerInvariant();

            if (string.IsNullOrWhiteSpace(username) ||
                string.IsNullOrWhiteSpace(password))
            {
                throw new Exception(
                    "Enter your username and password.");
            }

            using (SolemateDataContext db =
                new SolemateDataContext(global::SolemateShared.SharedDatabase.ConnectionString))
            {
                var account = db.SolemateAccounts
                    .FirstOrDefault(x =>
                        x.Username == username);

                if (account == null)
                    return null;

                var employee = db.Employees
                    .FirstOrDefault(x =>
                        x.EmployeeId == account.EmployeeId &&
                        x.IsActive);

                if (employee == null)
                    return null;

                bool valid = VerifyPassword(
                    password,
                    account.PasswordSalt,
                    account.PasswordHash);

                if (!valid)
                    return null;

                if (employee.RoleName != "Admin" &&
                    employee.RoleName != "Staff")
                {
                    return null;
                }

                return new SessionUser
                {
                    EmployeeId = employee.EmployeeId,
                    FullName = employee.FullName,
                    Username = account.Username,
                    Role = employee.RoleName
                };
            }
        }

        // =================================================
        // WORKFLOW LOG
        // =================================================

        private static void Log(
            SolemateDataContext db,
            string moduleName,
            string description = "")
        {
            if (string.IsNullOrWhiteSpace(description))
            {
                description = moduleName;
                moduleName = "Requisition";
            }

            db.SolemateWorkflowLogs.InsertOnSubmit(
                new SolemateWorkflowLog
                {
                    ModuleName = string.IsNullOrWhiteSpace(moduleName)
                        ? "Requisition"
                        : moduleName.Trim(),
                    Description = description,
                    CreatedAt = DateTime.Now
                });
        }

        // =================================================
        // INVENTORY - READ ONLY
        // =================================================

        public static List<Item> GetInventory()
        {
            using (SolemateDataContext db =
                new SolemateDataContext(global::SolemateShared.SharedDatabase.ConnectionString))
            {
                db.DeferredLoadingEnabled = false;

                return db.Items
                    .OrderBy(item => item.ItemName)
                    .ToList();
            }
        }

        // =================================================
        // CONVERT RESULTS TO DATATABLE
        // =================================================

        private static DataTable ToTable<T>(
            IEnumerable<T> records)
        {
            DataTable table = new DataTable();

            var properties =
                typeof(T).GetProperties();

            foreach (var property in properties)
            {
                Type type = Nullable.GetUnderlyingType(
                    property.PropertyType)
                    ?? property.PropertyType;

                table.Columns.Add(
                    property.Name,
                    type);
            }

            foreach (var record in records)
            {
                DataRow row = table.NewRow();

                foreach (var property in properties)
                {
                    row[property.Name] =
                        property.GetValue(record, null)
                        ?? DBNull.Value;
                }

                table.Rows.Add(row);
            }

            return table;
        }

        // =================================================
        // GET USER ACCOUNTS - ADMIN ONLY
        // =================================================

        public static DataTable GetUsers(
            SessionUser user)
        {
            using (SolemateDataContext db =
                new SolemateDataContext(global::SolemateShared.SharedDatabase.ConnectionString))
            {
                RequireRole(db, user, "Admin");

                var records =
                    (from account in db.SolemateAccounts

                     join employee in db.Employees
                     on account.EmployeeId
                     equals employee.EmployeeId

                     where employee.RoleName == "Admin" ||
                           employee.RoleName == "Staff"

                     select new
                     {
                         ID = employee.EmployeeId,

                         Name = employee.FullName,

                         account.Username,

                         Role = employee.RoleName,

                         Active = employee.IsActive
                     }).ToList();

                return ToTable(records);
            }
        }

        // =================================================
        // GET NOTIFICATIONS
        // =================================================

        public static DataTable GetNotifications(
            SessionUser user)
        {
            using (SolemateDataContext db =
                new SolemateDataContext(global::SolemateShared.SharedDatabase.ConnectionString))
            {
                RequireRole(
                    db,
                    user,
                    "Admin",
                    "Staff");

                var records = db.SolemateAlerts

                    .Where(x =>
                        x.EmployeeId == user.EmployeeId)

                    .OrderByDescending(x =>
                        x.CreatedAt)

                    .Select(x => new
                    {
                        ID = x.AlertId,
                        x.Message,
                        Date = x.CreatedAt
                    })

                    .ToList();

                return ToTable(records);
            }
        }

        // =================================================
        // GET WORKFLOW HISTORY - ADMIN ONLY
        // =================================================

        public static DataTable GetWorkflowLogs(
            SessionUser user)
        {
            using (SolemateDataContext db =
                new SolemateDataContext(global::SolemateShared.SharedDatabase.ConnectionString))
            {
                RequireRole(db, user, "Admin");

                var records = db.SolemateWorkflowLogs

                    .OrderByDescending(x =>
                        x.CreatedAt)

                    .Select(x => new
                    {
                        ID = x.LogId,
                        Module = x.ModuleName,
                        x.Description,
                        Date = x.CreatedAt
                    })

                    .ToList();

                return ToTable(records);
            }
        }
    }
}