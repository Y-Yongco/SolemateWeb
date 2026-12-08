using System;
using System.Configuration;
using System.Data.SqlClient;

namespace SolemateInventoryApp
{
    public static class DbHelper
    {
        public static string ConnectionString
        {
            get { return global::SolemateShared.SharedDatabase.ConnectionString; }
        }

        public static SolemateDataContextDataContext CreateContext()
        {
            return new SolemateDataContextDataContext(ConnectionString);
        }

        public static string GenerateReferenceNumber(string prefix)
        {
            string clean = string.IsNullOrWhiteSpace(prefix) ? "REF" : prefix.Trim().ToUpperInvariant();
            return clean + "-" + Guid.NewGuid().ToString("N");
        }

    }
}
