# 1. The FIPS County Key Illusion
You cannot just pad the state and county codes with zeros, merge them, and use that as a primary key. FIPS codes are not permanent. Counties get renamed, merged, split, or recoded over time (e.g., Oglala Lakota County, SD changed its FIPS code in 2015). Because NOAA, FEMA, and the Census took snapshots of the US map at different times, they disagree on what a county is. An inner join on raw FIPS codes will silently delete entire counties from your database.

# 2. The NOAA ↔ FEMA "Missing Link"
There is no ID that connects a specific NOAA weather event to a FEMA disaster declaration. Furthermore, they measure different things: NOAA records a physical weather event (a storm hitting a town), while FEMA records a political/administrative act (a governor requesting federal money for a region). You cannot do a row-to-row join between storm_events and fema_declarations.

# 3. The Implementation Plan
To solve this, you need to abandon the idea of a direct join and instead use a dimensional modeling approach. You will build a central "spine" for your geography and time, and attach NOAA and FEMA data to that spine independently.

## 1. Build a Canonical County Dimension (The Crosswalk):
Instead of relying on raw FIPS codes, you must create a dim_county table. This acts as a "crosswalk" or dictionary. You will download the Census Bureau's County Relationship Files (which track FIPS changes over time). This table will map every historical, alternate, or deprecated FIPS code to one single, stable canonical_county_id.

## 2. Clean and Route the Fact Tables:
Process your storm_events and fema_declarations tables independently.Read the raw cz_fips / fips_county_code from both.Look up the code in your dim_county crosswalk to assign the stable canonical_county_id.Crucial for NOAA: Filter out cz_type = 'Z' (Forecast Zones) and only keep cz_type = 'C' (Counties) so you are comparing apples to apples. If you leave Zones in, your county rankings will be severely skewed.

## 3. Harmonize the Disaster Taxonomy:
FEMA and NOAA use different names for the same events. You need to create a dim_disaster_type table that maps FEMA's incident_type (e.g., "Hurricane") and NOAA's event_type (e.g., "Hurricane (Typhoon)") to a shared category like "Tropical Cyclone".

## 4. Join Only at the Aggregate Level:
Since row-to-row joins are impossible, you join the datasets at the grain of County + Time Window + Event Category. You will write a query that asks: "In canonical county X, during Month Y, for Disaster Type Z, how many NOAA events occurred, how much damage was recorded, and was there an active FEMA declaration?" This correlation replaces the direct join.
