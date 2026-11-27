public with sharing class HapiFhirReaderDummy {
   /*private static final String BASE_URL = 'https://hapi.fhir.org/baseR4';

    public class PatientDTO {
        public String id;
        public String name;
        public String gender;
        public String birthDate;
    }

    public static PatientDTO[] readPatients(Integer limitCount) {
        PatientDTO[] patientList = new PatientDTO[]{};

        HttpRequest req = new HttpRequest();
        req.setEndpoint(BASE_URL + '/Patient?_count=' + limitCount + '&_format=json');
        req.setMethod('GET');
        req.setHeader('Accept', 'application/fhir+json');
        req.setTimeout(20000);

        HttpResponse res = new Http().send(req);

        if (res.getStatusCode() == 200) {
            Map<String, Object> bundle = (Map<String, Object>) JSON.deserializeUntyped(res.getBody());
            Object[] entries = (Object[]) bundle.get('entry');

            if (entries != null) {
                for (Object entryObj : entries) {
                    Map<String, Object> entry = (Map<String, Object>) entryObj;
                    Map<String, Object> resource = (Map<String, Object>) entry.get('resource');

                    PatientDTO dto = new PatientDTO();
                    dto.id = (String) resource.get('id');
                    dto.gender = (String) resource.get('gender');
                    dto.birthDate = (String) resource.get('birthDate');
                    dto.name = 'Unknown';

                    Object[] names = (Object[]) resource.get('name');
                    if (names != null && !names.isEmpty()) {
                        Map<String, Object> firstNameObj = (Map<String, Object>) names[0];
                        String family = (String) firstNameObj.get('family');
                        Object[] givens = (Object[]) firstNameObj.get('given');
                        String given = (givens != null && !givens.isEmpty()) ? String.valueOf(givens[0]) : '';
                        dto.name = (given + ' ' + (family != null ? family : '')).trim();
                    }

                    patientList.add(dto);
                    System.debug('Read Patient: ' + dto.name + ' (ID: ' + dto.id + ')');
                }
            }
        }
        return patientList;
    }*/
    private static final String BASE_URL = 'https://hapi.fhir.org/baseR4';

    public static Account[] loadPatientsToHealthCloud(Integer limitCount) {
        Account[] accountsToSave = new Account[]{};

        // 1. Get the Health Cloud 'Patient' Person Account RecordTypeId dynamically
       /* Id patientRecordTypeId = Schema.SObjectType.Account
            .getRecordTypeInfosByDeveloperName()
            .get('Patient')
            ?.getRecordTypeId();*/
          Id patientRecordTypeId = '012kO0000005eo7QAA';

        // 2. Call HAPI FHIR R4 endpoint
        HttpRequest req = new HttpRequest();
        req.setEndpoint(BASE_URL + '/Patient?_count=' + limitCount + '&_format=json');
        req.setMethod('GET');
        req.setHeader('Accept', 'application/fhir+json');
        req.setTimeout(20000);

        HttpResponse res = new Http().send(req);

        if (res.getStatusCode() != 200) {
            throw new CalloutException('HAPI FHIR Error (' + res.getStatusCode() + '): ' + res.getBody());
        }

        // 3. Parse FHIR Bundle and map fields to Health Cloud Person Account
        Map<String, Object> bundle = (Map<String, Object>) JSON.deserializeUntyped(res.getBody());
        Object[] entries = (Object[]) bundle.get('entry');

        if (entries != null) {
            for (Object entryObj : entries) {
                Map<String, Object> entry = (Map<String, Object>) entryObj;
                Map<String, Object> resource = (Map<String, Object>) entry.get('resource');

                String fhirId = (String) resource.get('id');
                String givenName = '';
                String familyName = 'Unknown Patient';

                // Extract Name
                Object[] names = (Object[]) resource.get('name');
                if (names != null && !names.isEmpty()) {
                    Map<String, Object> firstNameObj = (Map<String, Object>) names[0];
                    if (firstNameObj.get('family') != null) {
                        familyName = (String) firstNameObj.get('family');
                    }
                    Object[] givens = (Object[]) firstNameObj.get('given');
                    if (givens != null && !givens.isEmpty()) {
                        givenName = String.valueOf(givens[0]);
                    }
                }

                // Extract Phone / Email from telecom array
                String phoneVal = null;
                String emailVal = null;
                Object[] telecoms = (Object[]) resource.get('telecom');
                if (telecoms != null) {
                    for (Object telObj : telecoms) {
                        Map<String, Object> tel = (Map<String, Object>) telObj;
                        String systemType = (String) tel.get('system');
                        if (systemType == 'phone' && phoneVal == null) {
                            phoneVal = (String) tel.get('value');
                        } else if (systemType == 'email' && emailVal == null) {
                            emailVal = (String) tel.get('value');
                        }
                    }
                }

                // Build Health Cloud Person Account record
                Account patientAcc = new Account();
                if (patientRecordTypeId != null) {
                    patientAcc.RecordTypeId = patientRecordTypeId;
                }
                patientAcc.FirstName = givenName;
                patientAcc.LastName = familyName; // Required field on Person Account
                patientAcc.Phone = phoneVal;
                patientAcc.PersonEmail = emailVal;

                // Map Birth Date (FHIR format is YYYY-MM-DD)
                String birthDateStr = (String) resource.get('birthDate');
                if (String.isNotBlank(birthDateStr) && birthDateStr.length() == 10) {
                    patientAcc.PersonBirthdate = Date.valueOf(birthDateStr);
                }

                // Map Gender (Capitalize 'male' -> 'Male', 'female' -> 'Female')
                String genderStr = (String) resource.get('gender');
                if (String.isNotBlank(genderStr)) {
                    patientAcc.PersonGender = genderStr.capitalize();
                }

                // Store FHIR ID in standard AccountNumber (or your custom External ID)
                //patientAcc.AccountNumber = 'FHIR-' + fhirId;
                patientAcc.FHIR_Patient_ID__c = fhirId;
                accountsToSave.add(patientAcc);
            }
        }

        // 4. Insert into Health Cloud
        if (!accountsToSave.isEmpty()) {
            upsert accountsToSave FHIR_Patient_ID__c;
            System.debug('Successfully loaded ' + accountsToSave.size() + ' patients into Health Cloud.');
        }

        return accountsToSave;
    }

    //POST Code 
    public class PatientUpdateRequest {
        public String fhirId;
        public String firstName;
        public String lastName;
        public String email;
        public String phone;
        public String gender;
        public String birthDate;
        public String street;
        public String city;
        public String state;
        public String postalCode;
        public String country;
        public Boolean active;
    }

    public static void bulkUpdatePatients(PatientUpdateRequest[] updateRequests) {
        if (updateRequests == null || updateRequests.isEmpty()) {
            return;
        }

        Map<String, PatientUpdateRequest> requestMap = new Map<String, PatientUpdateRequest>();
        for (PatientUpdateRequest req : updateRequests) {
            if (String.isNotBlank(req.fhirId)) {
                requestMap.put(req.fhirId, req);
            }
        }

        if (requestMap.isEmpty()) {
            return;
        }

        Http http = new Http();

        // Step 1: Fetch current state of all target Patients from HAPI FHIR
        String joinedIds = String.join(new List<String>(requestMap.keySet()), ',');
        String searchUrl = BASE_URL + '/Patient?_id=' + EncodingUtil.urlEncode(joinedIds, 'UTF-8') + '&_format=json';

        HttpRequest getReq = new HttpRequest();
        getReq.setEndpoint(searchUrl);
        getReq.setMethod('GET');
        getReq.setHeader('Accept', 'application/fhir+json');
        getReq.setTimeout(30000);

        HttpResponse getRes = http.send(getReq);
        if (getRes.getStatusCode() != 200) {
            throw new CalloutException('Failed to fetch patients (' + getRes.getStatusCode() + '): ' + getRes.getBody());
        }

        Map<String, Object> searchBundle = (Map<String, Object>) JSON.deserializeUntyped(getRes.getBody());
        Object[] entries = (Object[]) searchBundle.get('entry');

        if (entries == null || entries.isEmpty()) {
            System.debug('No matching patients found on HAPI FHIR.');
            return;
        }

        // Step 2: Compare incoming values against current FHIR values; only queue if changed
        Object[] transactionEntries = new Object[]{};

        for (Object entryObj : entries) {
            Map<String, Object> entry = (Map<String, Object>) entryObj;
            Map<String, Object> patient = (Map<String, Object>) entry.get('resource');
            String fhirId = (String) patient.get('id');
            PatientUpdateRequest updates = requestMap.get(fhirId);

            if (updates == null) {
                continue;
            }

            Boolean hasChanges = false;

            // A. Scalar fields (gender, birthDate, active)
            if (String.isNotBlank(updates.gender)) {
                String normalizedGender = updates.gender.toLowerCase();
                if (normalizedGender != (String) patient.get('gender')) {
                    patient.put('gender', normalizedGender);
                    hasChanges = true;
                }
            }

            if (String.isNotBlank(updates.birthDate) && updates.birthDate != (String) patient.get('birthDate')) {
                patient.put('birthDate', updates.birthDate);
                hasChanges = true;
            }

            if (updates.active != null && updates.active != (Boolean) patient.get('active')) {
                patient.put('active', updates.active);
                hasChanges = true;
            }

            // B. Name (HumanName array)
            if (String.isNotBlank(updates.firstName) || String.isNotBlank(updates.lastName)) {
                Object[] names = (Object[]) patient.get('name');
                Map<String, Object> primaryName;
                Boolean isNewNameObj = false;

                if (names != null && !names.isEmpty()) {
                    primaryName = (Map<String, Object>) names[0];
                } else {
                    primaryName = new Map<String, Object>{ 'use' => 'official' };
                    names = new Object[]{ primaryName };
                    isNewNameObj = true;
                }

                if (String.isNotBlank(updates.lastName) && updates.lastName != (String) primaryName.get('family')) {
                    primaryName.put('family', updates.lastName);
                    hasChanges = true;
                }

                if (String.isNotBlank(updates.firstName)) {
                    Object[] currentGivens = (Object[]) primaryName.get('given');
                    String currentFirst = (currentGivens != null && !currentGivens.isEmpty())
                        ? String.valueOf(currentGivens[0])
                        : null;

                    if (updates.firstName != currentFirst) {
                        primaryName.put('given', new String[]{ updates.firstName });
                        hasChanges = true;
                    }
                }

                if (hasChanges || isNewNameObj) {
                    patient.put('name', names);
                }
            }

            // C. Telecom (Email & Phone)
            if (String.isNotBlank(updates.email) || String.isNotBlank(updates.phone)) {
                Object[] telecomList = (Object[]) patient.get('telecom');
                if (telecomList == null) {
                    telecomList = new Object[]{};
                }

                Boolean emailChanged = String.isNotBlank(updates.email)
                    && upsertTelecomIfChanged(telecomList, 'email', updates.email, 'home');
                Boolean phoneChanged = String.isNotBlank(updates.phone)
                    && upsertTelecomIfChanged(telecomList, 'phone', updates.phone, 'mobile');

                if (emailChanged || phoneChanged) {
                    patient.put('telecom', telecomList);
                    hasChanges = true;
                }
            }

            // D. Address
            if (String.isNotBlank(updates.street) || String.isNotBlank(updates.city) ||
                String.isNotBlank(updates.state)  || String.isNotBlank(updates.postalCode) ||
                String.isNotBlank(updates.country)) {

                Object[] addresses = (Object[]) patient.get('address');
                Map<String, Object> primaryAddress;
                Boolean addressChanged = false;

                if (addresses != null && !addresses.isEmpty()) {
                    primaryAddress = (Map<String, Object>) addresses[0];
                } else {
                    primaryAddress = new Map<String, Object>{ 'use' => 'home' };
                    addresses = new Object[]{ primaryAddress };
                }

                if (String.isNotBlank(updates.street)) {
                    Object[] currentLines = (Object[]) primaryAddress.get('line');
                    String currentStreet = (currentLines != null && !currentLines.isEmpty())
                        ? String.valueOf(currentLines[0])
                        : null;
                    if (updates.street != currentStreet) {
                        primaryAddress.put('line', new String[]{ updates.street });
                        addressChanged = true;
                    }
                }
                if (String.isNotBlank(updates.city) && updates.city != (String) primaryAddress.get('city')) {
                    primaryAddress.put('city', updates.city);
                    addressChanged = true;
                }
                if (String.isNotBlank(updates.state) && updates.state != (String) primaryAddress.get('state')) {
                    primaryAddress.put('state', updates.state);
                    addressChanged = true;
                }
                if (String.isNotBlank(updates.postalCode) && updates.postalCode != (String) primaryAddress.get('postalCode')) {
                    primaryAddress.put('postalCode', updates.postalCode);
                    addressChanged = true;
                }
                if (String.isNotBlank(updates.country) && updates.country != (String) primaryAddress.get('country')) {
                    primaryAddress.put('country', updates.country);
                    addressChanged = true;
                }

                if (addressChanged) {
                    patient.put('address', addresses);
                    hasChanges = true;
                }
            }

            // Only include in Transaction Bundle if at least one field actually changed
            if (hasChanges) {
                System.debug('Changes detected for Patient ID: ' + fhirId + ' -> Queuing PUT');
                transactionEntries.add(new Map<String, Object>{
                    'resource' => patient,
                    'request'  => new Map<String, Object>{
                        'method' => 'PUT',
                        'url'    => 'Patient/' + fhirId
                    }
                });
            } else {
                System.debug('No changes detected for Patient ID: ' + fhirId + ' -> Skipping');
            }
        }

        // Step 3: Skip POST entirely if nothing changed across all patients
        if (transactionEntries.isEmpty()) {
            System.debug('All patients are already up to date. No POST callout needed.');
            return;
        }

        Map<String, Object> transactionBundle = new Map<String, Object>{
            'resourceType' => 'Bundle',
            'type'         => 'transaction',
            'entry'        => transactionEntries
        };

        HttpRequest postReq = new HttpRequest();
        postReq.setEndpoint(BASE_URL);
        postReq.setMethod('POST');
        postReq.setHeader('Content-Type', 'application/fhir+json');
        postReq.setHeader('Accept', 'application/fhir+json');
        postReq.setBody(JSON.serialize(transactionBundle));
        postReq.setTimeout(30000);

        HttpResponse postRes = http.send(postReq);

        if (postRes.getStatusCode() == 200) {
            System.debug('Successfully updated ' + transactionEntries.size() + ' modified patient(s).');
        } else {
            throw new CalloutException('Transaction failed (' + postRes.getStatusCode() + '): ' + postRes.getBody());
        }
    }

    // Returns true only if the telecom value was added or modified
    private static Boolean upsertTelecomIfChanged(Object[] telecomList, String systemType, String newValue, String useType) {
        for (Object telObj : telecomList) {
            Map<String, Object> tel = (Map<String, Object>) telObj;
            if ((String) tel.get('system') == systemType) {
                if (newValue == (String) tel.get('value')) {
                    return false; // Identical value already exists; no change
                }
                tel.put('value', newValue);
                return true;
            }
        }
        telecomList.add(new Map<String, Object>{
            'system' => systemType,
            'value'  => newValue,
            'use'    => useType
        });
        return true;
    }
}