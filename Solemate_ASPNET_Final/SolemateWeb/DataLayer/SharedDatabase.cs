using System;
using System.Configuration;
using System.Data.SqlClient;

namespace SolemateShared
{
    // Every library runs inside the host executable and reads its configuration.
    internal static class SharedDatabase
    {
        internal const string ConnectionName = "SolemateConnectionString";

        internal static string ConnectionString
        {
            get
            {
                var setting = ConfigurationManager.ConnectionStrings[ConnectionName];
                if (setting == null || string.IsNullOrWhiteSpace(setting.ConnectionString))
                    throw new ConfigurationErrorsException("Missing SolemateConnectionString in the startup executable configuration.");
                var builder = new SqlConnectionStringBuilder(setting.ConnectionString);
                if (!string.Equals(builder.InitialCatalog, "SolemateDB", StringComparison.OrdinalIgnoreCase))
                    throw new ConfigurationErrorsException("The shared connection must target SolemateDB.");
                return builder.ConnectionString;
            }
        }
    }
}
