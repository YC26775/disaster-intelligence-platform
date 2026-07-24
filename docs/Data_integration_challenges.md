# 1. The FIPS County Key Illusion
You cannot just pad the state and county codes with zeros, merge them, and use that as a primary key. FIPS codes are not permanent. Counties get renamed, merged, split, or recoded over time (e.g., Oglala Lakota County, SD changed its FIPS code in 2015). Because NOAA, FEMA, and the Census took snapshots of the US map at different times, they disagree on what a county is. An inner join on raw FIPS codes will silently delete entire counties from your database.

# 2. The NOAA ↔ FEMA "Missing Link"
There is no ID that connects a specific NOAA weather event to a FEMA disaster declaration. Furthermore, they measure different things: NOAA records a physical weather event (a storm hitting a town), while FEMA records a political/administrative act (a governor requesting federal money for a region). You cannot do a row-to-row join between storm_events and fema_declarations.
