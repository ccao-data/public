##### Setup #####

library(DBI)
library(data.table)
library(dplyr)
library(ggplot2)
library(ggspatial)
library(glue)
library(jsonlite)
library(openxlsx)
library(purrr)
library(ptaxsim)
library(readr)
library(sf)
library(tidyr)



# Define input path for agency EAV report .csv
# .csv file is converted PDF report from Clerk's office of agency EAV which
# calls out railroad; report is necessary to provide railroad assessed values
# as CCAO data is missing PIN-level AV for railroad class PINs

input_path <- "data/input/railroad_eav_by_agency_clerk.csv"

# Setup PTAXSIM DB connection.
# This database file is not kept under version control. See these docs for
# instructions showing how to download it (make sure to adjust the year to
# "2023" in all file paths):
# https://github.com/ccao-data/ptaxsim/#database-installation
ptaxsim_db_conn <- DBI::dbConnect(
  RSQLite::SQLite(),
  "./ptaxsim-2023.0.0.db"
)

# Setup ATHENA DB connection
# Optionally enable query caching and unload
noctua::noctua_options(cache_size = 10, unload = TRUE)

# Establish connection to Athena
AWS_ATHENA_CONN_NOCTUA <- dbConnect(
  noctua::athena(),
  rstudio_conn_tab = FALSE
)

# Analysis year
base_year <- 2023

##### Read and clean .csv with railroad AV #####

# Read and clean clerk eav agency report which was converted to .csv
agencies_eav_rr <- readr::read_csv(input_path) %>%
  select("agency_num" = 1, "agency_name" = 3, "ag_rr_eav_og" = 29)

# Filter out unneeded rows by keeping only those that match agency_num pattern
# Fix the few agencies with incorrect agency_name and railroad_eav
agencies_eav_rr <- agencies_eav_rr %>%
  filter(grepl("..-.{4}-.{3}", agency_num)) %>%
  mutate(
    agency_num =
      stringr::str_extract(
        agency_num, "..-.{4}-.{3}"
      )
  ) %>%
  mutate(
    ag_rr_eav_og =
      ifelse(agency_num == "01-0020-000", 557995667,
        ag_rr_eav_og
      )
  )

##### Agency counter-factual EAV setup #####
eq_df <- DBI::dbGetQuery(
  ptaxsim_db_conn, "
  SELECT year, eq_factor_final AS eq_fct
  FROM eq_factor
  "
)

agencies <- DBI::dbGetQuery(
  ptaxsim_db_conn,
  glue_sql("
  SELECT
      year,
      agency_num,
      cty_cook_eav AS ag_eav_og,
      total_final_rate AS ag_rate_og,
      total_ext AS ag_ext_og
  FROM agency
  WHERE year = {base_year}
  ",
    .con = ptaxsim_db_conn
  )
)

tax_codes <- dbGetQuery(
  ptaxsim_db_conn,
  glue_sql("
    SELECT *
    FROM tax_code
    WHERE year = '2023'
    ")
)

# Since we only need to use tax codes to pull PINs and TIFs within
# alities we will query tax codes that are within muni taxing agencies
muni_tax_codes <- dbGetQuery(
  ptaxsim_db_conn,
  glue_sql("
    SELECT a.agency_name, a.minor_type, b.*
    FROM agency_info a
    LEFT JOIN tax_code b
    USING (agency_num)
    WHERE minor_type = 'MUNI'
    AND year = '2023'
    ")
)


# Join equalization factor to calculate new railroad and total EAV
# Join agency_dt from ptaxsim db to clerk agency EAV data
agencies_eav_rr_ct <- agencies_eav_rr %>%
  mutate(
    agency_num = gsub("-", "", agency_num),
    year = 2023
  ) %>%
  left_join(eq_df, by = "year") %>%
  mutate(ag_rr_eav_ct = ceiling(eq_fct * as.numeric(ag_rr_eav_og))) %>%
  left_join(agencies, by = c("year", "agency_num")) %>%
  mutate(
    ag_eav_no_rr = ag_eav_og - ag_rr_eav_og,
    ag_eav_ct = ag_eav_no_rr + ag_rr_eav_ct,
    ag_eav_diff = ag_eav_ct - ag_eav_og,
    ag_rate_ct = round((ag_ext_og / ag_eav_ct) * 100, 3),
    ag_rate_diff = ag_rate_og - ag_rate_ct
  ) %>%
  select(
    year, agency_num,
    eq_fct, ag_rate_og, ag_rate_ct,
    ag_rate_diff, ag_eav_og, ag_eav_ct,
    ag_rr_eav_og, ag_rr_eav_ct
  ) %>%
  filter(!is.na(ag_rate_og))

##### Calculate tax bills at PIN level with new base #####

# Pull PINs that are within a ality by specifying tax codes
pins <- dbGetQuery(
  ptaxsim_db_conn,
  glue_sql("
    SELECT *
    FROM pin
    WHERE year = {base_year}
    AND tax_code_num IN ({muni_tax_codes$tax_code_num*})
  ",
    .con = ptaxsim_db_conn
  )
)

# Create new agency table with counter-factual agency EAV
agency_dt_ct <- lookup_agency(2023, unique(pins$tax_code_num)) %>%
  select(-agency_total_eav) %>%
  left_join(agencies_eav_rr_ct, by = c("year", "agency_num")) %>%
  select(year, tax_code, agency_num, agency_name,
    agency_major_type, agency_minor_type,
    agency_total_eav = ag_eav_ct, agency_total_ext
  ) %>%
  setDT(key = c("year", "tax_code", "agency_num"))

# Calculate actual and counter-factual rates by tax code
tax_code_rates_ct <- tax_codes %>%
  left_join(agencies_eav_rr_ct, by = c("year", "agency_num")) %>%
  group_by(year, tax_code_num) %>%
  summarise(
    tc_rate_og = sum(agency_rate, na.rm = TRUE),
    tc_rate_ct = sum(ag_rate_ct, na.rm = TRUE),
    tc_rate_diff = tc_rate_og - tc_rate_ct
  )

# Load actual and counter-factual tax bills for all pins in TY2023
tax_bills <- tax_bill(2023, unique(pins$pin)) %>%
  group_by(pin, tax_code, class) %>%
  summarise(
    final_tax = sum(final_tax),
    av = first(av),
    eav = first(eav)
  )

tax_bills_ct <- tax_bill(2023, unique(pins$pin), agency_dt = agency_dt_ct) %>%
  group_by(pin, tax_code, class) %>%
  summarise(final_tax_ct = sum(final_tax))

# Join actual and counterfactual bills, counterfactual tax code rates, and
# tax code to ality crosswalk to ID ality of each PIN
tax_bills_by_muni <- tax_bills %>%
  left_join(tax_bills_ct, by = c("pin", "tax_code", "class")) %>%
  rename(tax_code_num = tax_code) %>%
  left_join(muni_tax_codes, by = "tax_code_num", "year") %>%
  left_join(tax_code_rates_ct, by = "tax_code_num", "year") %>%
  left_join(ccao::class_dict %>%
    select(
      class = class_code, major_class_code, major_class_type
    )) %>%
  filter(major_class_code %in% c("2", "5A", "5B"))

# Query from pin.universe to determine which RR PINs are in TIFs
rr_pins <- dbGetQuery(
  conn = AWS_ATHENA_CONN_NOCTUA,
  glue_sql(
    "SELECT DISTINCT
  pin,
  tax_data_year,
  class,
  tax_tif_district_num,
  tax_tif_district_name,
  tax_code
  FROM vw_pin_universe
  WHERE tax_data_year = '2023'
  AND class = 'RR'
  "
  )
)

# Create binary to indicate whether a railroad PIN is within a TIF
in_tif <- rr_pins %>%
  unnest(c(tax_tif_district_name, tax_tif_district_num)) %>%
  select(pin) %>%
  unique() %>%
  mutate(in_tif = 1)

# Join RR PINs and TIF binary to muni tax codes to be added to al summary
rr_pins_tifs <- rr_pins %>%
  rename(tax_code_num = tax_code) %>%
  left_join(muni_tax_codes, by = "tax_code_num") %>%
  left_join(in_tif, by = "pin") %>%
  group_by(agency_name, agency_num) %>%
  summarise(
    rr_pin_count = n(),
    rr_pin_in_tif_count = sum(in_tif, na.rm = TRUE)
  ) %>%
  mutate(share_rr_pin_in_tif = round(rr_pin_in_tif_count / rr_pin_count, 4))

# Create summary stats at al agency level
muni_summary <- tax_bills_by_muni %>%
  group_by(agency_name, agency_num) %>%
  summarise(
    across(
      c(tc_rate_og, tc_rate_ct),
      ~ round(median(.x, na.rm = TRUE), 2)
    )
  ) %>%
  mutate(
    tc_rate_og = tc_rate_og / 100,
    tc_rate_ct = tc_rate_ct / 100,
    rate_pct_change =
      (tc_rate_ct - tc_rate_og) / tc_rate_og
  ) %>%
  left_join(agencies_eav_rr_ct %>%
    select(
      agency_num, ag_eav_og, ag_eav_ct,
      ag_rr_eav_og, ag_rr_eav_ct
    ), by = "agency_num") %>%
  mutate(
    perc_rr_eav = round(ag_rr_eav_og / ag_eav_og, 4),
    perc_rr_eav_ct = round(ag_rr_eav_ct / ag_eav_ct, 4),
    perc_eav_change = round((ag_eav_ct - ag_eav_og) / ag_eav_og, 4),
    eav_change = ag_eav_ct - ag_eav_og
  ) %>%
  filter(!is.na(ag_eav_og)) %>%
  left_join(
    tax_bills_by_muni %>%
      mutate(tax_bill_diff = final_tax_ct - final_tax) %>%
      group_by(agency_num,
        major_class = substr(major_class_code, 1, 1)
      ) %>%
      summarise(
        across(
          c(final_tax, final_tax_ct, tax_bill_diff),
          ~ median(.x, na.rm = TRUE)
        )
      )
  ) %>%
  left_join(rr_pins_tifs, by = "agency_num") %>%
  pivot_wider(
    values_from = c(final_tax, final_tax_ct, tax_bill_diff),
    names_from = major_class
  )

# Look into cumulative tax savings for residential pins in the top 5 muni
top_five_all_pins <- tax_bills_by_muni %>%
  filter(tax_ality_num %in% top_five_muni$agency_num) %>%
  filter(major_class_code == "2")

top_five_all_pins <- top_five_all_pins %>%
  mutate(tax_bill_diff = final_tax_ct - final_tax)


sum(abs(top_five_all_pins$tax_bill_diff))

##### Export to Excel #####

# Select and rename fields for export
export <- muni_summary %>%
  mutate(
    ag_rr_eav_og = as.numeric(ag_rr_eav_og),
    eav_change = as.numeric(eav_change),
    ag_eav_og = as.numeric(ag_eav_og),
    ag_eav_ct = as.numeric(ag_eav_ct)
  ) %>%
  arrange(-desc(tax_bill_diff_2)) %>%
  select(
    `al Taxing Agency` = agency_name.x,
    `Total TY2023 EAV (Actual)` = ag_eav_og,
    `al TY2023 RR EAV (Actual)` = ag_rr_eav_og,
    `RR Proportion of EAV` = perc_rr_eav,
    `al Counterfactual RR EAV` = ag_rr_eav_ct,
    `Total Counterfactual EAV` = ag_eav_ct,
    `Counterfactual EAV Increase ($)` = eav_change,
    `Counterfactual EAV Increase (%)` = perc_eav_change,
    `Counterfactual Cumulative Tax Rate Diff (%)` = rate_pct_change,
    `Residential Tax Bill (TY23)` = final_tax_2,
    `Residential Tax Bill (Counterfactual)` = final_tax_ct_2,
    `C/I Tax Bill (TY23)` = final_tax_5,
    `C/I Tax Bill (Counterfactual)` = final_tax_ct_5,
    `Median Residential Bill Diff ($)` = tax_bill_diff_2,
    `Median Bill Diff ($)` = tax_bill_diff_5,
    `RR Pin Count` = rr_pin_count,
    `RR Pins in TIF` = rr_pin_in_tif_count,
    `Share of RR PINs in TIF (%)` = share_rr_pin_in_tif
  )


# Create workbook
export %>%
  openxlsx::write.xlsx(
    "data/output/railroad-output.xlsx",
    sheetName = "alities",
    asTable = TRUE
  )

# Load workbook for styling
wb <- loadWorkbook("./data/output/railroad-output.xlsx")

# Create column styles
style_price <- createStyle(numFmt = "$#,##0")
style_2digit <- createStyle(numFmt = "$#,##0.00")
style_pct <- createStyle(numFmt = "PERCENTAGE")

# Apply styling
addStyle(
  wb, 1,
  style = style_price,
  rows = 1:1000, cols = 2:6,
  gridExpand = TRUE
)

addStyle(
  wb, 1,
  style = style_2digit,
  rows = 1:1000, cols = 9:15,
  gridExpand = TRUE
)

addStyle(
  wb, 1,
  style = style_pct,
  rows = 1:1000, cols = c(col2int(7:8), 18),
  gridExpand = TRUE
)

col2int("A:AB")

setColWidths(wb, sheet = 1, cols = 1, widths = "auto")

setRowHeights(wb, sheet = 1, rows = 1, heights = 30, wrap = TRUE)

# Overwrite workbook
saveWorkbook(wb, "data/output/railroad-output.xlsx", overwrite = TRUE)

##### Maps for the summary report #####

# Add pin10 to rr_pins in order to query pin geographies from ptaxsim db
rr_pins <- rr_pins %>%
  mutate(pin10 = substr(pin, 1, 10))

# Lookup pin geo for railroad pins

rr_pins_geo <- lookup_pin10_geometry(2023, rr_pins$pin10,
  conn = ptaxsim_db_conn
) %>%
  st_as_sf(wkt = "geometry", crs = 4326)

# Isolate alities with the greatest impact to res. tax bills

top_five_muni <- muni_summary %>%
  slice_max(order_by = -tax_bill_diff_2, n = 5) %>%
  select(
    agency_name = agency_name.x,
    agency_num = agency_num
  )

# Load in shapefiles for munipal boundaries
muni_shp <- st_read(paste0(
  "https://opendata.arcgis.com/api/v3/datasets/",
  "534226c6b1034985aca1e14a2eb234af_2/downloads/",
  "data?format=geojson&spatialRefId=4326&where=1%3D1"
), quiet = TRUE) %>%
  filter(AGENCY_DESC %in% top_five_muni$agency_name)


# Load cook county boundary

cook_cnty_shp <- st_read(paste0(
  "https://opendata.arcgis.com/api/v3/datasets/",
  "ea127f9e96b74677892722069c984198_1/downloads/",
  "data?format=geojson&spatialRefId=4326&where=1%3D1"
), quiet = TRUE)


# Plot Cook County railroad parcels and top five alities

ggplot() +
  annotation_map_tile(type = "cartolight", zoomin = 0) +
  geom_sf(
    data = muni_shp,
    aes(fill = AGENCY_DESC),
    linewidth = .5
  ) +
  geom_sf(data = rr_pins_geo) +
  geom_sf(data = cook_cnty_shp, fill = "transparent") +
  annotation_scale(location = "br") +
  scale_fill_brewer(name = "", palette = "Set2") +
  guides(color = guide_legend(override.aes = list(size = 5))) +
  theme_void() +
  theme(
    legend.title = element_text(size = 10),
    legend.text = element_text(size = 8),
    legend.key.size = unit(16, "points"),
    legend.position = "right"
  )

# Function to create class parcel maps of select municipalities

get_top_muni_map <- function(agency_num,
                             muni_name,
                             tax_ality_num,
                             class.x,
                             class.y,
                             pin,
                             pin10,
                             major_class,
                             AGENCY_DESC,
                             major_class_fct) {
  tc_ehc <- taxing_ality %>% # nolint
    filter(tax_municipality_num == agency_num)

  pins_ehc <- DBI::dbGetQuery(
    ptaxsim_db_conn,
    glue_sql("
    SELECT pin, class
    FROM pin
    WHERE tax_code_num IN ({tc_ehc$tax_code*})
    AND year = 2023
    ",
      .con = ptaxsim_db_conn
    )
  )


  pins_ehc <- pins_ehc %>%
    left_join(rr_pins, by = "pin") %>%
    mutate(
      class = ifelse(
        !is.na(class.y), class.y, class.x
      ),
      pin10 = substr(pin, 1, 10)
    ) %>%
    group_by(pin10) %>%
    summarise(class = first(class))

  pins_ehc_geo <- lookup_pin10_geometry(year = 2023, pin10 = pins_ehc$pin10) %>%
    st_as_sf(wkt = "geometry", crs = 4326)

  pins_ehc_geo <- pins_ehc_geo %>%
    left_join(pins_ehc) %>%
    mutate(
      major_class = substr(class, 1, 1),
      major_class_fct = recode_factor(
        major_class,
        "2" = "Residential",
        "3" = "Commercial/Industrial",
        "5" = "Commercial/Industrial",
        "R" = "Railroad",
        "0" = "Other",
        "1" = "Other",
        "6" = "Other",
        "7" = "Other",
        "9" = "Other",
        "8" = "Other"
      )
    )

  bound_muni_ehc <- muni_shp %>%
    filter(AGENCY_DESC == muni_name)

  ggplot() +
    annotation_map_tile(type = "cartolight", zoomin = -1) +
    geom_sf(
      data = pins_ehc_geo,
      aes(fill = major_class_fct),
      alpha = 0.5,
      linewidth = 0.1
    ) +
    geom_sf(
      data = bound_muni_ehc,
      fill = "transparent",
      linewidth = 1
    ) +
    annotation_scale(location = "br") +
    scale_fill_brewer(name = "", palette = "Set1") +
    guides(color = guide_legend(override.aes = list(size = 5))) +
    theme_void() +
    theme(
      legend.title = element_text(size = 14),
      legend.text = element_text(size = 12),
      legend.key.size = unit(24, "points"),
      legend.position = "bottom"
    )
}

get_top_muni_map("031200000", "VILLAGE OF SOUTH HOLLAND")
