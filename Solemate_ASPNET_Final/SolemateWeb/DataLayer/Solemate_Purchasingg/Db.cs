using System;
using System.Collections.Generic;
using System.Data;
using System.Linq;
using System.Reflection;
using Solemate_Purchasingg;

namespace SolematePurchasing.Data
{
    internal static class Db
    {
        internal static SolemateDataContext Open()
        {
            return new SolemateDataContext(global::SolemateShared.SharedDatabase.ConnectionString);
        }

        internal static int? NullableInt(object value)
        {
            if (value == null || value == DBNull.Value)
            {
                return null;
            }

            return Convert.ToInt32(value);
        }

        internal static void Execute(
            Action<SolemateDataContext> action)
        {
            using (var db = Open())
            {
                action(db);
            }
        }

        internal static DataTable Query<T>(
            Func<SolemateDataContext,
            IEnumerable<T>> query)
        {
            using (var db = Open())
            {
                DataTable table = new DataTable();

                PropertyInfo[] properties =
                    typeof(T).GetProperties(
                        BindingFlags.Instance |
                        BindingFlags.Public
                    );

                foreach (PropertyInfo property in properties)
                {
                    Type type =
                        Nullable.GetUnderlyingType(
                            property.PropertyType
                        ) ?? property.PropertyType;

                    table.Columns.Add(
                        property.Name,
                        type
                    );
                }

                foreach (T row in query(db))
                {
                    object[] values = properties
                        .Select(p =>
                            p.GetValue(row, null)
                            ?? DBNull.Value)
                        .ToArray();

                    table.Rows.Add(values);
                }

                return table;
            }
        }
    }

    public sealed class EmployeeSession
    {
        public int Id { get; private set; }

        public string Name { get; private set; }

        public string Role { get; private set; }

        public bool IsAdmin
        {
            get
            {
                return Role == "Admin";
            }
        }

        public EmployeeSession(int id)
        {
            using (var db = Db.Open())
            {
                var employee = db.Employees
                    .SingleOrDefault(e =>
                        e.EmployeeId == id &&
                        e.IsActive &&
                        (
                            e.RoleName == "Admin" ||
                            e.RoleName == "Staff"
                        )
                    );

                if (employee == null)
                {
                    throw new InvalidOperationException(
                        "Active employee not found."
                    );
                }

                Id = employee.EmployeeId;
                Name = employee.FullName;
                Role = employee.RoleName;
            }
        }
    }
}