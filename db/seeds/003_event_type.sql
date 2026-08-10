-- =====================================================================
-- 003_event_type.sql -- NOAA event label -> analytical category
--
-- Covers the full NWS Directive 10-1605 standardised list (1996-present),
-- not just the 34 labels present in 1996, so back- and forward-fills load
-- without a schema change. Legacy spellings NOAA has used over the years
-- are included at the bottom.
--
-- Categories are chosen to be comparable with FEMA incidentType at the
-- county x time aggregate grain -- the only grain at which the two
-- sources may be joined at all.
--
-- The loader auto-registers any label NOT listed here with category
-- 'Unclassified' rather than dropping the event, and verify/noaa.sql
-- FAILS if any exist. A taxonomy gap should be loud, not lossy.
-- =====================================================================

INSERT INTO event_type (noaalabel, normalizedcategory) VALUES
    -- Tornadic
    ('Tornado',                     'Tornado'),
    ('Funnel Cloud',                'Tornado'),
    ('Waterspout',                  'Tornado'),
    -- Convective
    ('Hail',                        'Hail'),
    ('Marine Hail',                 'Hail'),
    ('Thunderstorm Wind',           'Thunderstorm'),
    ('Marine Thunderstorm Wind',    'Thunderstorm'),
    ('Lightning',                   'Thunderstorm'),
    ('Marine Lightning',            'Thunderstorm'),
    -- Flooding
    ('Flash Flood',                 'Flood'),
    ('Flood',                       'Flood'),
    ('Coastal Flood',               'Flood'),
    ('Lakeshore Flood',             'Flood'),
    ('Heavy Rain',                  'Flood'),
    -- Winter
    ('Winter Storm',                'Winter'),
    ('Winter Weather',              'Winter'),
    ('Heavy Snow',                  'Winter'),
    ('Lake-Effect Snow',            'Winter'),
    ('Blizzard',                    'Winter'),
    ('Ice Storm',                   'Winter'),
    ('Sleet',                       'Winter'),
    ('Freezing Fog',                'Winter'),
    ('Frost/Freeze',                'Winter'),
    ('Cold/Wind Chill',             'Winter'),
    ('Extreme Cold/Wind Chill',     'Winter'),
    ('Avalanche',                   'Winter'),
    -- Tropical
    ('Hurricane (Typhoon)',         'Tropical Cyclone'),
    ('Hurricane',                   'Tropical Cyclone'),
    ('Marine Hurricane/Typhoon',    'Tropical Cyclone'),
    ('Tropical Storm',              'Tropical Cyclone'),
    ('Marine Tropical Storm',       'Tropical Cyclone'),
    ('Tropical Depression',         'Tropical Cyclone'),
    ('Marine Tropical Depression',  'Tropical Cyclone'),
    ('Storm Surge/Tide',            'Tropical Cyclone'),
    -- Wind (non-convective)
    ('High Wind',                   'Wind'),
    ('Strong Wind',                 'Wind'),
    ('Marine High Wind',            'Wind'),
    ('Marine Strong Wind',          'Wind'),
    -- Heat & drought
    ('Heat',                        'Heat'),
    ('Excessive Heat',              'Heat'),
    ('Drought',                     'Drought'),
    -- Fire
    ('Wildfire',                    'Wildfire'),
    -- Coastal / marine hazards
    ('High Surf',                   'Coastal Marine'),
    ('Rip Current',                 'Coastal Marine'),
    ('Sneakerwave',                 'Coastal Marine'),
    ('Seiche',                      'Coastal Marine'),
    ('Astronomical Low Tide',       'Coastal Marine'),
    ('Tsunami',                     'Coastal Marine'),
    -- Visibility
    ('Dense Fog',                   'Fog Smoke'),
    ('Marine Dense Fog',            'Fog Smoke'),
    ('Dense Smoke',                 'Fog Smoke'),
    -- Dust
    ('Dust Storm',                  'Dust'),
    ('Dust Devil',                  'Dust'),
    -- Earth movement
    ('Debris Flow',                 'Landslide'),
    ('Landslide',                   'Landslide'),      -- pre-2007 name for Debris Flow
    -- Volcanic
    ('Volcanic Ash',                'Volcanic'),
    ('Volcanic Ashfall',            'Volcanic'),
    -- Legacy / variant spellings seen in older bulk files
    ('THUNDERSTORM WIND',           'Thunderstorm'),
    ('HAIL',                        'Hail'),
    ('TORNADO',                     'Tornado'),
    ('Hurricane/Typhoon',           'Tropical Cyclone'),
    ('Extreme Cold',                'Winter'),
    ('Excessive Cold',              'Winter'),
    ('Record Cold',                 'Winter'),
    ('Record Heat',                 'Heat'),
    -- Atmospheric/astronomical; NOAA does record these. Caught by the
    -- 'Unclassified' alarm on the first full 1996-2026 load.
    ('Northern Lights',             'Other')
ON CONFLICT (noaalabel) DO UPDATE
    SET normalizedcategory = EXCLUDED.normalizedcategory;
