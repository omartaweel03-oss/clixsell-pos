# Bank of Israel representative rates — genuine responses (test fixtures)

Retrieved 2026-11-29 from the official endpoint, unmodified (byte for byte):

    https://edge.boi.gov.il/FusionEdgeServer/sdmx/v2/data/dataflow/BOI.STATISTICS/EXR/1.0/RER_<CUR>_ILS?startperiod=2026-11-01&endperiod=2026-11-29&format=csv

| file | SHA-256 |
|---|---|
| RER_USD_ILS_2026-11.csv | c596f29ae2666e138c50ff4bc2f9acec7539c4276c15546619a6ee8966dee686 |
| RER_EUR_ILS_2026-11.csv | 575252deb3546f205fcae184b18144be2794712a4b43c4fb339b4066b1254e41 |
| RER_JOD_ILS_2026-11.csv | 4aa789fc5c53cb2d8f17ca1284d3ceb908920f51e7ff9e44d296d470011adeeb |

Verified: daily series (FREQ D), BASE_CURRENCY = the foreign currency, COUNTER_CURRENCY = ILS (value = ILS per unit),
UNIT_MULT 0 (quoted per 1 unit), TIME_PERIOD = publication date (working days only), RELEASE_STATUS YP.
No official correction was observed in this window; a changed value for an already recorded date is stored as a new
revision (FxService.recordPublished).
