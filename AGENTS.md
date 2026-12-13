## Scenario

This repo is a system for a fund administrator, Meridian. Everyday, Meridian receives new files from 12 partners:
- fund registers, as CSV and XLSX files
- zip files, which contains PDF statements

Files are received in 2 ways:
- Pushed from vendors over SFTP
- Collection from vendors SFTP server or API

These files should be processed via a system deployed on Kubernetes. The files should be picked up, unzipped, extracted and then load the data into a database. For PDFs, key figures are read also extracted. There is also a web UI for the operations team with the file status including an attached AI assistant.

Processing that unzips the files, reads the CSV and XLSX registers, and loads the results into a database. It
also extracts the key figures from the PDFs.

A web UI for the operations team should:
- List of all files
- Show status of each file; status should include:
  - RECEIVED
  - LOADED
  - FAILED
- FAILED status should also include the reason
- Allow reprocessing each file
- Allow downloading of the original file

The AI assistant for the operations team to ask about file status, such as the status of the files from the different partners.

## Infra

The system should be deployed on Azure.

For resource naming, use the abbreviations: https://learn.microsoft.com/en-us/azure/cloud-adoption-framework/ready/azure-best-practices/resource-abbreviations

## App Deployment

App deployment is done via Azure cicd.
